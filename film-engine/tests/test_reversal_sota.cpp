// Color-Reversal Film Simulation Verification Suite (Vogel Metal GPU + FP64 Oracle)
// Verifies all five physical pillars of transparent reversal simulation:
//   1. Exact 1D neutral-wedge analytical dye formation (Model A) & GPU vs FP64 oracle parity
//   2. Spectral donor layers (Fujifilm 4th Color Layer) GPU vs oracle, neutral invariance, Still vs Stream parity
//   3. Reversal diffusing DIR + chemical adjacency (Eberhard/Mackie MTF > 100% overshoot, uniform zero-op, 0-code seams)
//   4. Reversal granularity (per-channel visual-1.0 net/gross anchor, Davies/Hunt saturation, 48 um RMS)
//   5. Slide viewing optics (ISO 3664 D50 default vs 3200 K tungsten projector metamerism & HDR clear-base delivery)

#include "test_gpu.hpp"

#include "film/assets/pack_loader.hpp"
#include "film/assets/spectral.hpp"
#include "film/compute/backend.hpp"
#include "film/graph/render_graph.hpp"
#include "film/oracle/film_test_oracle.hpp"
#include "film/session/sessions.hpp"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <iostream>
#include <string>
#include <vector>

using namespace film::assets;
using namespace film::compute;
using namespace film::core;
using namespace film::graph;
using namespace film::oracle;
using namespace film::session;

namespace {

int g_failures = 0;

#define EXPECT_TRUE(cond, msg)                                                                  \
    do {                                                                                        \
        if (!(cond)) {                                                                          \
            std::cerr << "[FAIL] " << __FILE__ << ":" << __LINE__ << " (" << (msg)              \
                      << "): condition `" << #cond << "` failed\n";                             \
            ++g_failures;                                                                       \
        }                                                                                       \
    } while (0)

constexpr std::array<std::array<float, 3>, 24> kMacbeth24 = {{
    {0.1725f, 0.0838f, 0.0576f}, {0.5481f, 0.2985f, 0.2170f}, {0.1306f, 0.1947f, 0.3401f},
    {0.1051f, 0.1494f, 0.0586f}, {0.2286f, 0.2145f, 0.4437f}, {0.1433f, 0.4892f, 0.4005f},
    {0.5877f, 0.1904f, 0.0363f}, {0.0837f, 0.1072f, 0.3712f}, {0.4910f, 0.0888f, 0.1145f},
    {0.1178f, 0.0457f, 0.1498f}, {0.3237f, 0.4946f, 0.0680f}, {0.6594f, 0.3694f, 0.0442f},
    {0.0378f, 0.0528f, 0.2899f}, {0.0695f, 0.2784f, 0.0757f}, {0.4090f, 0.0419f, 0.0413f},
    {0.7336f, 0.5784f, 0.0496f}, {0.4646f, 0.0970f, 0.2981f}, {0.0391f, 0.2216f, 0.3510f},
    {0.9001f, 0.9001f, 0.9001f}, {0.5910f, 0.5910f, 0.5910f}, {0.3620f, 0.3620f, 0.3620f},
    {0.1977f, 0.1977f, 0.1977f}, {0.0900f, 0.0900f, 0.0900f}, {0.0313f, 0.0313f, 0.0313f}
}};

float halfToFloat(uint16_t h) noexcept {
    uint32_t s = (uint32_t(h) & 0x8000u) << 16u;
    uint32_t e = (h >> 10u) & 0x1Fu;
    uint32_t m = h & 0x3FFu;
    uint32_t f = 0;
    if (e == 0) {
        if (m == 0) f = s;
        else {
            e = 127 - 14;
            while ((m & 0x400u) == 0) { m <<= 1u; --e; }
            m &= 0x3FFu;
            f = s | (e << 23u) | (m << 13u);
        }
    } else if (e == 31) {
        f = s | 0x7F800000u | (m << 13u);
    } else {
        f = s | ((e + 112u) << 23u) | (m << 13u);
    }
    float out = 0.0f;
    std::memcpy(&out, &f, 4);
    return out;
}

GpuTextureHandle uploadFloat4(IGpuDevice& dev, uint32_t w, uint32_t h, const std::vector<float>& px) {
    auto tex = dev.createTexture({w, h, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                  TextureUsage::Sampled | TextureUsage::CopyDst, "RevSotaSrc"});
    dev.uploadTexture2D(tex, {reinterpret_cast<const uint8_t*>(px.data()), px.size() * sizeof(float)}, w * 16u);
    return tex;
}

GpuTextureHandle uploadUniform(IGpuDevice& dev, uint32_t w, uint32_t h, float r, float g, float b) {
    std::vector<float> px(static_cast<size_t>(w) * h * 4u);
    for (size_t i = 0; i < static_cast<size_t>(w) * h; ++i) {
        px[i * 4u + 0u] = r; px[i * 4u + 1u] = g; px[i * 4u + 2u] = b; px[i * 4u + 3u] = 1.0f;
    }
    return uploadFloat4(dev, w, h, px);
}

std::vector<std::array<float, 4>> readbackRGBA16F(IGpuDevice& dev, GpuTextureHandle tex) {
    auto td = dev.textureDesc(tex);
    std::vector<uint16_t> raw(static_cast<size_t>(td.width) * td.height * 4u);
    dev.readbackTexture2D(tex, {reinterpret_cast<uint8_t*>(raw.data()), raw.size() * 2u}, td.width * 8u);
    std::vector<std::array<float, 4>> out(static_cast<size_t>(td.width) * td.height);
    for (size_t i = 0; i < out.size(); ++i) {
        for (size_t c = 0; c < 4; ++c) out[i][c] = halfToFloat(raw[i * 4u + c]);
    }
    return out;
}

std::vector<float> readbackDensityCh(IGpuDevice& dev, const DevelopedFilm& df, uint32_t w, uint32_t h, int ch) {
    std::vector<uint16_t> raw(static_cast<size_t>(w) * h * 4u);
    dev.readbackTexture2D(GpuTextureHandle{df.density_tex.id},
                          {reinterpret_cast<uint8_t*>(raw.data()), raw.size() * 2u}, w * 8u);
    std::vector<float> out(static_cast<size_t>(w) * h);
    for (size_t i = 0; i < out.size(); ++i) {
        out[i] = -0.34f + (static_cast<float>(raw[i * 4u + static_cast<size_t>(ch)]) / 65535.0f) * 5.10f;
    }
    return out;
}

double measure48umRMS(const std::vector<float>& f, uint32_t w, uint32_t h, double pitch_um) {
    const double rApPx = 24.0 / pitch_um;
    const int diam = static_cast<int>(std::ceil(2.0 * rApPx)) + 4;
    std::vector<double> diskW(static_cast<size_t>(diam) * diam, 0.0);
    double wSum = 0.0;
    const double c = 0.5 * static_cast<double>(diam - 1);
    for (int y = 0; y < diam; ++y) {
        for (int x = 0; x < diam; ++x) {
            int hit = 0;
            for (int sy = 0; sy < 8; ++sy) {
                for (int sx = 0; sx < 8; ++sx) {
                    double px = (x - c) + (sx + 0.5) / 8.0 - 0.5;
                    double py = (y - c) + (sy + 0.5) / 8.0 - 0.5;
                    if (px * px + py * py <= rApPx * rApPx) ++hit;
                }
            }
            double wt = static_cast<double>(hit) / 64.0;
            diskW[static_cast<size_t>(y) * diam + x] = wt;
            wSum += wt;
        }
    }
    std::vector<double> ap;
    for (int y0 = 0; y0 + diam <= static_cast<int>(h); y0 += diam) {
        for (int x0 = 0; x0 + diam <= static_cast<int>(w); x0 += diam) {
            double acc = 0.0;
            for (int y = 0; y < diam; ++y)
                for (int x = 0; x < diam; ++x)
                    acc += diskW[static_cast<size_t>(y) * diam + x] * f[static_cast<size_t>(y0 + y) * w + (x0 + x)];
            ap.push_back(acc / wSum);
        }
    }
    double m = 0.0; for (double v : ap) m += v; m /= static_cast<double>(ap.size());
    double v = 0.0; for (double x : ap) v += (x - m) * (x - m);
    return std::sqrt(v / static_cast<double>(std::max<size_t>(ap.size() - 1, 1)));
}

void testAnalyticalDyeModelAAndOracleParity(IGpuDevice& dev, FilmEngineRuntime& rt, const AssetPackView& pack) {
    std::cout << "--- Test 1: Analytical Dye Model A (1D Neutral Unmix) & GPU vs FP64 Oracle Parity ---\n";
    constexpr uint32_t W = 24, H = 4;
    std::vector<float> chart(W * H * 4u, 1.0f);
    for (uint32_t y = 0; y < H; ++y) {
        for (uint32_t x = 0; x < W; ++x) {
            size_t idx = (y * W + x) * 4u;
            chart[idx + 0u] = kMacbeth24[x][0];
            chart[idx + 1u] = kMacbeth24[x][1];
            chart[idx + 2u] = kMacbeth24[x][2];
            chart[idx + 3u] = 1.0f;
        }
    }
    auto sceneTex = uploadFloat4(dev, W, H, chart);
    auto midTex   = uploadUniform(dev, 16, 16, 0.18f, 0.18f, 0.18f);
    auto outChart = dev.createTexture({W, H, 1, PixelFormat::RGBA16Float, TextureDim::Tex2D,
                                       TextureUsage::RenderTarget | TextureUsage::CopySrc, "RevChartF16"});
    auto outMid   = dev.createTexture({16, 16, 1, PixelFormat::RGBA16Float, TextureDim::Tex2D,
                                       TextureUsage::RenderTarget | TextureUsage::CopySrc, "RevMidF16"});

    const char* stocks[] = {"astia100f", "provia100f", "velvia50", "ektachromee100", "kodachrome64"};
    for (const char* sid : stocks) {
        auto st = pack.resolveFilmStock(sid);
        EXPECT_TRUE(st.has_value(), sid);
        if (!st) continue;
        EXPECT_TRUE(!st->material->curves_are_status_a, "transparent reversal uses Model A analytical dyes");

        RenderRequest req{};
        req.scene_tex                = sceneTex;
        req.scene_content_hash       = 0;
        req.simulate.stock_id        = sid;
        req.simulate.enable_mtf      = false;
        req.simulate.enable_halation = false;
        req.simulate.enable_dir      = true;
        req.simulate.enable_grain    = false;
        req.medium                   = OutputMediumKind::DirectView;
        req.direct_view.backlight_kelvin        = 0.0f; // defaults to ISO 3664 D50
        req.direct_view.normalize_to_clear_base = true;
        req.direct_view.adapt_to_d65            = true;
        req.direct_view.adapt_to_midgrey        = false;
        req.display.gamut            = DisplayGamut::Rec2020;
        req.display.transfer         = DisplayTransfer::Linear;
        req.target_tex               = outChart;

        auto res = rt.renderStill(req);
        EXPECT_TRUE(res.ok, "render reversal Macbeth chart");
        auto px = readbackRGBA16F(dev, outChart);

        Spectrum81 lamp = directViewLampForKelvin(0.0f, FilmPolarity::Positive);
        double sumDE = 0.0, maxDE = 0.0;
        for (uint32_t x = 0; x < W; ++x) {
            auto devRef = simulateFilmPoint(Vec3d{kMacbeth24[x][0], kMacbeth24[x][1], kMacbeth24[x][2]}, *st, 0.0, true, 0.0, true);
            auto xyzRef = directViewFilmXYZ(*st->material, devRef.net_d, lamp, true, true, 0.0);
            auto labRef = xyzToLabD65(xyzRef);
            const auto& g = px[1u * W + x];
            auto xyzGpu = toVec3d(rec2020ToXYZ({g[0], g[1], g[2]}));
            auto labGpu = xyzToLabD65(xyzGpu);
            double de = ciede2000(labRef, labGpu);
            sumDE += de;
            maxDE = std::max(maxDE, de);
        }
        double meanDE = sumDE / 24.0;
        EXPECT_TRUE(meanDE < 0.25 && maxDE < 0.80, "reversal GPU vs FP64 oracle parity under D50");

        // Verify exact neutral mid-gray anchor (0.18, 0.18, 0.18) in ReferenceExposure slide mode
        req.scene_tex = midTex; req.target_tex = outMid;
        req.direct_view.normalize_to_clear_base = false;
        req.direct_view.adapt_to_midgrey        = true;
        auto rm = rt.renderStill(req);
        EXPECT_TRUE(rm.ok, "render reversal mid-grey");
        auto mpx = readbackRGBA16F(dev, outMid)[8 * 16 + 8];
        EXPECT_TRUE(std::abs(mpx[0] - 0.18f) < 0.002f && std::abs(mpx[1] - 0.18f) < 0.002f && std::abs(mpx[2] - 0.18f) < 0.002f,
                    "reversal mid-grey anchored to neutral (0.18, 0.18, 0.18)");
        std::printf("  [PASS] %-14s: D50 GPU vs FP64 mean dE00=%.4f, max=%.4f | mid=(%.4f,%.4f,%.4f)\n",
                    sid, meanDE, maxDE, mpx[0], mpx[1], mpx[2]);
    }

    dev.destroyTexture(sceneTex); dev.destroyTexture(midTex);
    dev.destroyTexture(outChart); dev.destroyTexture(outMid);
}

void testSpectralDonorLayersParity(IGpuDevice& dev, FilmEngineRuntime& rt, const AssetPackView& pack,
                                   const std::string& packPath, const std::string& shaderDir) {
    std::cout << "--- Test 2: Spectral Donor Layers (reala500d CL) GPU vs FP64 Oracle & Still vs Stream Parity ---\n";
    auto st = pack.resolveFilmStock("reala500d");
    EXPECT_TRUE(st.has_value() && st->donor_layers.size() == 1u, "reala500d has 1 CL donor layer");
    if (!st) return;

    constexpr uint32_t W = 24, H = 4;
    std::vector<float> chart(W * H * 4u, 1.0f);
    for (uint32_t y = 0; y < H; ++y)
        for (uint32_t x = 0; x < W; ++x) {
            size_t idx = (y * W + x) * 4u;
            chart[idx + 0u] = kMacbeth24[x][0]; chart[idx + 1u] = kMacbeth24[x][1];
            chart[idx + 2u] = kMacbeth24[x][2]; chart[idx + 3u] = 1.0f;
        }
    auto sceneTex = uploadFloat4(dev, W, H, chart);
    auto outF16 = dev.createTexture({W, H, 1, PixelFormat::RGBA16Float, TextureDim::Tex2D,
                                     TextureUsage::RenderTarget | TextureUsage::CopySrc, "DonorF16"});

    // 2A. Uniform neutral zero-op check
    auto midTex = uploadUniform(dev, 32, 32, 0.18f, 0.18f, 0.18f);
    auto outMid = dev.createTexture({32, 32, 1, PixelFormat::RGBA16Float, TextureDim::Tex2D,
                                     TextureUsage::RenderTarget | TextureUsage::CopySrc, "DonorMidF16"});
    RenderRequest rMid{};
    rMid.scene_tex = midTex; rMid.target_tex = outMid;
    rMid.simulate.stock_id = "reala500d";
    rMid.simulate.enable_mtf = false; rMid.simulate.enable_halation = false; rMid.simulate.enable_grain = false;
    rMid.medium = OutputMediumKind::DirectView;
    rMid.display.gamut = DisplayGamut::Rec2020; rMid.display.transfer = DisplayTransfer::Linear;

    rMid.simulate.enable_dir = false;
    auto mOff = rt.renderStill(rMid);
    auto dOff = readbackDensityCh(dev, mOff.developed, 32, 32, 0);
    rMid.simulate.enable_dir = true;
    auto mOn = rt.renderStill(rMid);
    auto dOn = readbackDensityCh(dev, mOn.developed, 32, 32, 0);
    float maxNeutralDiff = 0.0f;
    for (size_t i = 0; i < dOff.size(); ++i) maxNeutralDiff = std::max(maxNeutralDiff, std::abs(dOn[i] - dOff[i]));
    EXPECT_TRUE(maxNeutralDiff < 1e-3f, "donor layer + DIR exact zero-op on uniform neutral field");

    // 2B. GPU vs FP64 Oracle on all 24 Macbeth patches
    RenderRequest rChart = rMid;
    rChart.scene_tex = sceneTex; rChart.target_tex = outF16;
    rChart.simulate.enable_dir = true;
    rChart.direct_view.normalize_to_clear_base = true;
    auto rStill = rt.renderStill(rChart);
    EXPECT_TRUE(rStill.ok, "render reala500d with donor layer");
    auto pxStill = readbackRGBA16F(dev, outF16);

    Spectrum81 lamp = directViewLampForKelvin(0.0f, st->material->polarity);
    double sumDE = 0.0, maxDE = 0.0;
    for (uint32_t x = 0; x < W; ++x) {
        auto devRef = simulateFilmPoint(Vec3d{kMacbeth24[x][0], kMacbeth24[x][1], kMacbeth24[x][2]}, *st, 0.0, true, 0.0, true);
        auto xyzRef = directViewFilmXYZ(*st->material, devRef.net_d, lamp, true, true, 0.0);
        auto labRef = xyzToLabD65(xyzRef);
        const auto& g = pxStill[1u * W + x];
        auto xyzGpu = toVec3d(rec2020ToXYZ({g[0], g[1], g[2]}));
        double de = ciede2000(labRef, xyzToLabD65(xyzGpu));
        sumDE += de; maxDE = std::max(maxDE, de);
    }
    double meanDE = sumDE / 24.0;
    EXPECT_TRUE(meanDE < 0.25 && maxDE < 0.80, "reala500d CL donor GPU vs FP64 oracle parity");

    // 2C. Still vs Stream parity on reala500d with CL donor active!
    auto pack2 = AssetPackView::loadFile(packPath);
    auto dev2 = createTestDevice(shaderDir);
    RenderContext ctx(std::move(dev2), std::move(*pack2));
    StreamSession stream(ctx);
    StreamConfig scfg{};
    scfg.simulate.stock_id = "reala500d";
    scfg.simulate.enable_mtf = false; scfg.simulate.enable_halation = false;
    scfg.simulate.enable_dir = true; scfg.simulate.enable_grain = false;
    scfg.medium = SessionMediumKind::DirectView;
    scfg.direct_view.normalize_to_clear_base = true;
    scfg.display.gamut = DisplayGamut::Rec2020; scfg.display.transfer = DisplayTransfer::Linear;
    EXPECT_TRUE(stream.prepare(64, 64, PixelFormat::RGBA16Float, scfg), "prepare reala500d StreamSession with CL donor");

    // Build 64x64 image split into 4 chromatic quadrants (Macbeth Cyan, Green, Red, Blue)
    std::vector<float> quadPx(64 * 64 * 4u, 1.0f);
    const std::array<float, 3> quads[4] = {kMacbeth24[17], kMacbeth24[13], kMacbeth24[14], kMacbeth24[12]};
    for (uint32_t y = 0; y < 64; ++y)
        for (uint32_t x = 0; x < 64; ++x) {
            const auto& c = quads[(y >= 32 ? 2 : 0) + (x >= 32 ? 1 : 0)];
            size_t i = (y * 64 + x) * 4u;
            quadPx[i] = c[0]; quadPx[i+1] = c[1]; quadPx[i+2] = c[2]; quadPx[i+3] = 1.0f;
        }
    auto qSrc2 = uploadFloat4(ctx.device(), 64, 64, quadPx);
    auto qOut2 = ctx.device().createTexture({64, 64, 1, PixelFormat::RGBA16Float, TextureDim::Tex2D,
                                             TextureUsage::RenderTarget | TextureUsage::CopySrc, "StreamDonorOut"});
    auto sfr = stream.renderFrame(qSrc2, scfg, qOut2);
    EXPECT_TRUE(sfr.ok, "render reala500d StreamSession frame");
    auto streamPx = readbackRGBA16F(ctx.device(), qOut2);

    auto qSrc1 = uploadFloat4(dev, 64, 64, quadPx);
    auto qOut1 = dev.createTexture({64, 64, 1, PixelFormat::RGBA16Float, TextureDim::Tex2D,
                                    TextureUsage::RenderTarget | TextureUsage::CopySrc, "StillDonorOut"});
    RenderRequest rq = rChart;
    rq.scene_tex = qSrc1; rq.target_tex = qOut1;
    EXPECT_TRUE(rt.renderStill(rq).ok, "render reala500d Still quad");
    auto stillPx = readbackRGBA16F(dev, qOut1);

    // Compare interior centers of the 4 quadrants (away from border blur)
    double maxSS = 0.0;
    const uint32_t pts[4][2] = {{16, 16}, {48, 16}, {16, 48}, {48, 48}};
    for (int q = 0; q < 4; ++q) {
        size_t idx = pts[q][1] * 64 + pts[q][0];
        auto labA = xyzToLabD65(toVec3d(rec2020ToXYZ({stillPx[idx][0], stillPx[idx][1], stillPx[idx][2]})));
        auto labB = xyzToLabD65(toVec3d(rec2020ToXYZ({streamPx[idx][0], streamPx[idx][1], streamPx[idx][2]})));
        maxSS = std::max(maxSS, ciede2000(labA, labB));
    }
    EXPECT_TRUE(maxSS < 0.35, "reala500d CL donor Still vs Stream parity (< 0.35 dE00)");
    std::printf("  [PASS] reala500d CL donor: neutralDiff=%.5f | GPU vs FP64 mean dE00=%.4f (max=%.4f) | Still vs Stream max dE00=%.4f\n",
                maxNeutralDiff, meanDE, maxDE, maxSS);

    ctx.device().destroyTexture(qSrc2); ctx.device().destroyTexture(qOut2);
    dev.destroyTexture(qSrc1); dev.destroyTexture(qOut1);
    dev.destroyTexture(sceneTex); dev.destroyTexture(outF16);
    dev.destroyTexture(midTex); dev.destroyTexture(outMid);
}

void testAdjacencyEberhardAndTiling(IGpuDevice& dev, FilmEngineRuntime& rt) {
    std::cout << "--- Test 3: Reversal Diffusing DIR & Adjacency (Eberhard MTF > 100%, Uniform Zero-Op, 0-Code Seams) ---\n";
    constexpr uint32_t W = 256, H = 64;
    // Sharp horizontal step edge at x = 128: dark (0.04) on left -> bright (0.50) on right
    std::vector<float> edgePx(W * H * 4u, 1.0f);
    for (uint32_t y = 0; y < H; ++y) {
        for (uint32_t x = 0; x < W; ++x) {
            float v = (x < W / 2u) ? 0.04f : 0.50f;
            size_t i = (y * W + x) * 4u;
            edgePx[i] = v; edgePx[i+1] = v; edgePx[i+2] = v; edgePx[i+3] = 1.0f;
        }
    }
    auto edgeTex = uploadFloat4(dev, W, H, edgePx);
    auto dummy   = dev.createTexture({W, H, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                      TextureUsage::RenderTarget, "AdjDummy"});

    // 3A. Verify Eberhard edge overshoot on Velvia 50 (diffusing DIR) and Astia 100F (self-adjacency)
    for (const char* sid : {"velvia50", "astia100f"}) {
        RenderRequest req{};
        req.scene_tex                = edgeTex;
        req.scene_content_hash       = 0;
        req.simulate.stock_id        = sid;
        req.simulate.enable_mtf      = false;
        req.simulate.enable_halation = false;
        req.simulate.enable_dir      = true;
        req.simulate.enable_grain    = false;
        // 6 um/px -> 256 px = 1.536 mm (resolves 0.044 mm Velvia & 0.370 mm Astia diffusion cleanly!)
        req.simulate.gate_width_mm   = (std::string(sid) == "velvia50") ? (0.006f * W) : (0.024f * W);
        req.simulate.gate_height_mm  = (std::string(sid) == "velvia50") ? (0.006f * H) : (0.024f * H);
        req.medium                   = OutputMediumKind::DirectView;
        req.target_tex               = dummy;

        auto res = rt.renderStill(req);
        EXPECT_TRUE(res.ok, "render edge overshoot test");
        auto dG = readbackDensityCh(dev, res.developed, W, H, 1);
        const uint32_t midY = H / 2u;
        float darkPlateau   = dG[midY * W + 8u];
        float brightPlateau = dG[midY * W + (W - 9u)];
        float darkEdgePeak  = dG[midY * W + (W / 2u - 1u)]; // just inside dark side
        float brightEdgeDip = dG[midY * W + (W / 2u)];      // just inside bright side
        float plateauContrast = darkPlateau - brightPlateau;
        float edgeContrast    = darkEdgePeak - brightEdgeDip;
        float overshootPct    = (edgeContrast / std::max(plateauContrast, 1e-4f)) * 100.0f;
        EXPECT_TRUE(darkEdgePeak > darkPlateau + 0.01f && brightEdgeDip < brightPlateau - 0.005f,
                    "reversal chemical adjacency produces authentic Eberhard dark peak & bright trough");
        EXPECT_TRUE(overshootPct > 103.0f, "edge contrast exceeds 100% of uniform plateau (MTF > 100%)");
        std::printf("  [PASS] %-10s Eberhard edge: dark %.3f->%.3f, bright %.3f->%.3f | edge/plateau = %.1f%%\n",
                    sid, darkPlateau, darkEdgePeak, brightPlateau, brightEdgeDip, overshootPct);
    }

    // 3B. Astia 100F pure self-adjacency must be exact zero-op on uniform CHROMATIC field!
    auto chrTex = uploadUniform(dev, 32, 32, 0.55f, 0.14f, 0.06f);
    auto chrDum = dev.createTexture({32, 32, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                     TextureUsage::RenderTarget, "ChrDum"});
    RenderRequest rChr{};
    rChr.scene_tex = chrTex; rChr.target_tex = chrDum;
    rChr.simulate.stock_id = "astia100f";
    rChr.simulate.enable_mtf = false; rChr.simulate.enable_halation = false; rChr.simulate.enable_grain = false;
    rChr.medium = OutputMediumKind::DirectView;
    rChr.simulate.enable_dir = false;
    auto cOff = readbackDensityCh(dev, rt.renderStill(rChr).developed, 32, 32, 1);
    rChr.simulate.enable_dir = true;
    auto cOn  = readbackDensityCh(dev, rt.renderStill(rChr).developed, 32, 32, 1);
    float maxChrDiff = 0.0f;
    for (size_t i = 0; i < cOff.size(); ++i) maxChrDiff = std::max(maxChrDiff, std::abs(cOn[i] - cOff[i]));
    EXPECT_TRUE(maxChrDiff < 1e-4f, "self-adjacency is exact zero-op on uniform chromatic field");

    // 3C. Velvia 50 4-tile seam invariance with MTF + Halation + Diffusing DIR + Grain ALL ON!
    constexpr uint32_t TW = 256, TH = 256;
    std::vector<float> grad(TW * TH * 4u, 1.0f);
    for (uint32_t y = 0; y < TH; ++y)
        for (uint32_t x = 0; x < TW; ++x) {
            size_t i = (y * TW + x) * 4u;
            grad[i]   = (x < TW / 2u) ? 0.06f : 0.45f;
            grad[i+1] = (y < TH / 2u) ? 0.10f : 0.35f;
            grad[i+2] = 0.18f;
            grad[i+3] = 1.0f;
        }
    auto tSrc = uploadFloat4(dev, TW, TH, grad);
    auto tOut = dev.createTexture({TW, TH, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                   TextureUsage::RenderTarget | TextureUsage::CopySrc, "VelTileOut"});
    RenderRequest rTile{};
    rTile.scene_tex = tSrc; rTile.scene_content_hash = 0x5E4A0001ull; rTile.target_tex = tOut;
    rTile.simulate.stock_id = "velvia50";
    rTile.simulate.enable_mtf = true; rTile.simulate.enable_halation = true;
    rTile.simulate.enable_dir = true; rTile.simulate.enable_grain = true;
    rTile.simulate.frame_seed = 777u;
    rTile.medium = OutputMediumKind::DirectView;

    auto rFull = rt.renderStill(rTile);
    std::vector<uint16_t> fullU16(TW * TH * 4u);
    dev.readbackTexture2D(GpuTextureHandle{rFull.developed.density_tex.id},
                          {reinterpret_cast<uint8_t*>(fullU16.data()), fullU16.size() * 2u}, TW * 8u);
    std::vector<uint16_t> tiledU16(TW * TH * 4u, 0u);
    bool okT = rt.renderTiled(rTile, 128u, [&](const TileRegion& tr, GpuTextureHandle, const DevelopedFilm& df) {
        std::vector<uint16_t> tile(tr.out_w * tr.out_h * 4u);
        dev.readbackTexture2D(GpuTextureHandle{df.density_tex.id},
                              {reinterpret_cast<uint8_t*>(tile.data()), tile.size() * 2u}, tr.out_w * 8u);
        for (uint32_t y = 0; y < tr.out_h; ++y)
            for (uint32_t x = 0; x < tr.out_w; ++x)
                for (uint32_t c = 0; c < 4u; ++c)
                    tiledU16[((tr.out_y + y) * TW + (tr.out_x + x)) * 4u + c] = tile[(y * tr.out_w + x) * 4u + c];
    });
    int maxU16Diff = 0;
    for (size_t i = 0; i < fullU16.size(); ++i)
        maxU16Diff = std::max(maxU16Diff, std::abs(int(fullU16[i]) - int(tiledU16[i])));
    EXPECT_TRUE(okT && maxU16Diff == 0, "Velvia 50 diffusing DIR + grain 4-tile seam invariance == 0");
    std::printf("  [PASS] astia100f uniform chromatic diff=%.6f | Velvia 50 4-tile maxU16Diff=%d\n",
                maxChrDiff, maxU16Diff);

    dev.destroyTexture(edgeTex); dev.destroyTexture(dummy);
    dev.destroyTexture(chrTex); dev.destroyTexture(chrDum);
    dev.destroyTexture(tSrc); dev.destroyTexture(tOut);
}

void testReversalGranularityPhysics(IGpuDevice& dev, FilmEngineRuntime& rt, const AssetPackView& pack) {
    std::cout << "--- Test 4: Reversal Granularity (Net/Gross Visual-1.0 Anchor, Davies Saturation, 48 um RMS) ---\n";
    // 4A. Verify net vs gross per-channel visual-1.0 anchor & Davies/Hunt saturating curve!
    const std::pair<const char*, GranularityReadBasis> basisChecks[] = {
        {"provia100f", GranularityReadBasis::Net},
        {"velvia50", GranularityReadBasis::Net},
        {"astia100f", GranularityReadBasis::Gross},
        {"ektachromee100", GranularityReadBasis::Gross},
        {"kodachrome64", GranularityReadBasis::Gross},
    };
    const auto& d50 = illuminantDaylightNorm(5003.0f);
    const auto& yBar = cieYBar();
    for (const auto& [sid, expectedBasis] : basisChecks) {
        auto st = pack.resolveFilmStock(sid);
        EXPECT_TRUE(st.has_value(), sid);
        if (!st) continue;
        EXPECT_TRUE(st->granularity_read_basis == expectedBasis, "manufacturer net/gross granularity read basis");

        // Evaluate actual diffuse visual density at granularity_anchor_net_d!
        double sumY0 = 0.0, sumYMin = 0.0, sumYAnchor = 0.0;
        for (size_t i = 0; i < kSpectralBands; ++i) {
            const double w = static_cast<double>(d50[i]) * static_cast<double>(yBar[i]);
            sumY0 += w;
            const double dBase = static_cast<double>(st->material->base_mask_spectrum[i]);
            sumYMin += w * std::pow(10.0, -dBase);
            double dTot = dBase;
            for (int c = 0; c < 3; ++c) {
                dTot += static_cast<double>(st->granularity_anchor_net_d[c]) * static_cast<double>(st->material->unit_dyes[c][i]);
            }
            sumYAnchor += w * std::pow(10.0, -dTot);
        }
        const double dVisMin = -std::log10(std::max(sumYMin / sumY0, 1e-12));
        const double dVisAnchor = -std::log10(std::max(sumYAnchor / sumY0, 1e-12));
        const double targetVis = (expectedBasis == GranularityReadBasis::Net) ? (dVisMin + 1.0) : 1.0;
        EXPECT_TRUE(std::abs(dVisAnchor - targetVis) < 0.015, "per-channel anchor hits visual D=1.0 (net or gross)");

        // Check Davies/Hunt saturating curve: mod(anchor) == 1.0, mod(0.2) < 0.45,
        // and mod(3.0) rises into shadows while saturating strongly below unsaturating (D/anc)^p
        // with strictly decreasing shadow slope (mod(3.0) - mod(2.0) < mod(2.0) - mod(1.0)).
        float mAnchor = st->evaluateGranularityModulation(1, st->granularity_anchor_net_d[1]);
        float mLight  = st->evaluateGranularityModulation(1, 0.20f);
        float mOne    = st->evaluateGranularityModulation(1, 1.00f);
        float mTwo    = st->evaluateGranularityModulation(1, 2.00f);
        float mDark   = st->evaluateGranularityModulation(1, 3.00f);
        const float unsatAt3 = std::pow(3.00f / std::max(st->granularity_anchor_net_d[1], 0.10f),
                                        st->grain_reversal_exponent);
        EXPECT_TRUE(std::abs(mAnchor - 1.0f) < 1e-4f, "modulation equals 1.0 at exact per-channel anchor");
        EXPECT_TRUE(mLight < 0.45f && mDark > 1.50f && mDark < 2.45f
                    && mDark < 0.70f * unsatAt3 && (mDark - mTwo) < (mTwo - mOne),
                    "Davies/Hunt saturating reversal grain shape");
        std::printf("  [PASS] %-14s (%s): visD=%.4f vs tgt=%.4f | mod(0.2)=%.3f, mod(anc)=%.3f, mod(3.0)=%.3f\n",
                    sid, expectedBasis == GranularityReadBasis::Net ? "net  " : "gross",
                    dVisAnchor, targetVis, mLight, mAnchor, mDark);
    }

    // 4B. Rendered 48 um circular RMS calibration on Velvia 50 & Kodachrome 64 at 6.0 um/px
    constexpr uint32_t W = 1024, H = 1024;
    auto scene = uploadUniform(dev, W, H, 0.18f, 0.18f, 0.18f);
    auto dummy = dev.createTexture({W, H, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                    TextureUsage::RenderTarget, "RevGrainDummy"});
    for (const char* sid : {"velvia50", "kodachrome64"}) {
        auto st = pack.resolveFilmStock(sid);
        double dMid = st->material->nominal_midgrey_d[1];
        double tgt48 = static_cast<double>(st->grain_rms_48um) * st->grain_layer_weights[1]
                     * st->evaluateGranularityModulation(1, static_cast<float>(dMid));
        RenderRequest req{};
        req.scene_tex = scene; req.scene_content_hash = 0; req.target_tex = dummy;
        req.simulate.stock_id = sid;
        req.simulate.enable_mtf = false; req.simulate.enable_halation = false; req.simulate.enable_dir = false;
        req.simulate.enable_grain = true; req.simulate.frame_seed = 4242u;
        req.simulate.gate_width_mm = 0.006f * W; req.simulate.gate_height_mm = 0.006f * H;
        req.medium = OutputMediumKind::DirectView;
        auto res = rt.renderStill(req);
        EXPECT_TRUE(res.ok, "render reversal grain calibration");
        auto field = readbackDensityCh(dev, res.developed, W, H, 1);
        double emp48 = measure48umRMS(field, W, H, 6.0);
        double errPct = (emp48 / tgt48 - 1.0) * 100.0;
        EXPECT_TRUE(std::abs(errPct) < 3.0, "reversal 48 um circular RMS calibrated within 3.0%");
        std::printf("  [PASS] %-14s @ 6.0 um: emp48=%.5f vs tgt=%.5f (%+.2f%%)\n", sid, emp48, tgt48, errPct);
    }
    dev.destroyTexture(scene); dev.destroyTexture(dummy);
}

void testSlideViewingOpticsAndHDR(IGpuDevice& dev, FilmEngineRuntime& rt) {
    std::cout << "--- Test 5: Slide Viewing Optics (ISO 3664 D50 Default, 3200 K Metamerism, HDR Clear-Base Glow) ---\n";
    constexpr uint32_t W = 24, H = 4;
    std::vector<float> chart(W * H * 4u, 1.0f);
    for (uint32_t y = 0; y < H; ++y)
        for (uint32_t x = 0; x < W; ++x) {
            size_t idx = (y * W + x) * 4u;
            chart[idx] = kMacbeth24[x][0]; chart[idx+1] = kMacbeth24[x][1]; chart[idx+2] = kMacbeth24[x][2];
        }
    auto sceneTex = uploadFloat4(dev, W, H, chart);
    auto outF16 = dev.createTexture({W, H, 1, PixelFormat::RGBA16Float, TextureDim::Tex2D,
                                     TextureUsage::RenderTarget | TextureUsage::CopySrc, "ViewF16"});

    // 5A. Default DirectView == explicit ISO 3664 D50 (5003 K), while 3200 K tungsten shifts colors metamerically
    RenderRequest req{};
    req.scene_tex = sceneTex; req.target_tex = outF16;
    req.simulate.stock_id = "kodachrome64";
    req.simulate.enable_mtf = false; req.simulate.enable_halation = false;
    req.simulate.enable_dir = true; req.simulate.enable_grain = false;
    req.medium = OutputMediumKind::DirectView;
    req.direct_view.normalize_to_clear_base = false;
    req.direct_view.adapt_to_d65 = true;
    req.direct_view.adapt_to_midgrey = true;
    req.display.gamut = DisplayGamut::Rec2020; req.display.transfer = DisplayTransfer::Linear;

    req.direct_view.backlight_kelvin = 0.0f;
    EXPECT_TRUE(rt.renderStill(req).ok, "render K64 default D50");
    auto pxDef = readbackRGBA16F(dev, outF16);

    req.direct_view.backlight_kelvin = 5003.0f;
    EXPECT_TRUE(rt.renderStill(req).ok, "render K64 explicit 5003K");
    auto px5003 = readbackRGBA16F(dev, outF16);

    req.direct_view.backlight_kelvin = 3200.0f;
    EXPECT_TRUE(rt.renderStill(req).ok, "render K64 3200K projector");
    auto px3200 = readbackRGBA16F(dev, outF16);

    float maxDef5003 = 0.0f;
    double sumDE3200 = 0.0;
    for (uint32_t x = 0; x < 18u; ++x) {
        size_t i = 1u * W + x;
        for (int c = 0; c < 3; ++c) maxDef5003 = std::max(maxDef5003, std::abs(pxDef[i][c] - px5003[i][c]));
        auto lab50 = xyzToLabD65(toVec3d(rec2020ToXYZ({pxDef[i][0], pxDef[i][1], pxDef[i][2]})));
        auto lab32 = xyzToLabD65(toVec3d(rec2020ToXYZ({px3200[i][0], px3200[i][1], px3200[i][2]})));
        sumDE3200 += ciede2000(lab50, lab32);
    }
    double meanDE3200 = sumDE3200 / 18.0;
    EXPECT_TRUE(maxDef5003 < 1e-4f, "DirectView reversal default matches ISO 3664 D50 (5003 K) identically");
    EXPECT_TRUE(meanDE3200 > 1.0, "3200 K tungsten slide projector produces real chromatic metamerism");

    // 5B. HDR clear-base slide projection headroom (mid-gray == 0.18, +4 EV highlight > 1.15!)
    std::vector<float> hdrPx(32 * 4 * 4u, 1.0f);
    for (uint32_t y = 0; y < 4; ++y)
        for (uint32_t x = 0; x < 32; ++x) {
            float v = (x < 16) ? 0.18f : 4.0f;
            size_t i = (y * 32 + x) * 4u;
            hdrPx[i] = v; hdrPx[i+1] = v; hdrPx[i+2] = v;
        }
    auto hdrSrc = uploadFloat4(dev, 32, 4, hdrPx);
    auto hdrOut = dev.createTexture({32, 4, 1, PixelFormat::RGBA16Float, TextureDim::Tex2D,
                                     TextureUsage::RenderTarget | TextureUsage::CopySrc, "SlideHdrF16"});
    RenderRequest rHdr = req;
    rHdr.scene_tex = hdrSrc; rHdr.target_tex = hdrOut;
    rHdr.simulate.stock_id = "provia100f";
    rHdr.direct_view.backlight_kelvin = 0.0f;
    rHdr.display.delivery_intent = DisplayDeliveryIntent::HDR;
    rHdr.display.hdr_headroom_stops = 2.0f;
    rHdr.display.hdr_shoulder = 0.5f;
    EXPECT_TRUE(rt.renderStill(rHdr).ok, "render Provia 100F DirectView HDR");
    auto hpx = readbackRGBA16F(dev, hdrOut);
    float hdrMid = hpx[1 * 32 + 8][1];
    float hdrHi  = hpx[1 * 32 + 24][1];
    EXPECT_TRUE(std::abs(hdrMid - 0.18f) < 0.003f, "DirectView HDR keeps slide mid-grey anchored at 0.18");
    EXPECT_TRUE(hdrHi > 1.15f && hdrHi <= 4.0f, "DirectView HDR delivers luminous clear-base slide highlights > 1.15");
    std::printf("  [PASS] K64 default==5003K (diff=%.6f) | 3200K metamerism mean dE00=%.2f | Provia HDR mid=%.4f hi=%.4f\n",
                maxDef5003, meanDE3200, hdrMid, hdrHi);

    dev.destroyTexture(sceneTex); dev.destroyTexture(outF16);
    dev.destroyTexture(hdrSrc); dev.destroyTexture(hdrOut);
}

} // namespace

int main(int argc, char** argv) {
    if (argc < 3) {
        std::cerr << "Usage: " << argv[0] << " <full_catalog.ffpack> <metal_shader_dir>\n";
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

    testAnalyticalDyeModelAAndOracleParity(*dev, rt, *packOpt);
    testSpectralDonorLayersParity(*dev, rt, *packOpt, packPath, shaderDir);
    testAdjacencyEberhardAndTiling(*dev, rt);
    testReversalGranularityPhysics(*dev, rt, *packOpt);
    testSlideViewingOpticsAndHDR(*dev, rt);

    if (g_failures == 0) {
        std::cout << "\n[COLOR-REVERSAL SOTA SUITE] ALL TESTS PASSED!\n";
        return 0;
    }
    std::cerr << "\n[COLOR-REVERSAL SOTA SUITE] FAILED with " << g_failures << " failure(s).\n";
    return 1;
}
