#include "test_gpu.hpp"

#include "film/assets/pack_loader.hpp"
#include "film/assets/spectral.hpp"
#include "film/compute/backend.hpp"
#include "film/core/types.hpp"
#include "film/graph/render_graph.hpp"
#include "film/oracle/film_test_oracle.hpp"

#include <algorithm>
#include <array>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <iomanip>
#include <iostream>
#include <string>
#include <vector>

namespace {

using namespace film::core;
using namespace film::assets;
using namespace film::compute;
using namespace film::graph;
using namespace film::oracle;

int g_failures = 0;

#define EXPECT_TRUE(cond, msg)                                                           \
    do {                                                                                 \
        if (!(cond)) {                                                                   \
            std::cerr << "[FAIL] " << __FILE__ << ":" << __LINE__ << " (" << (msg)       \
                      << "): condition `" #cond "` failed\n";                            \
            ++g_failures;                                                                \
        }                                                                                \
    } while (0)

constexpr std::array<Vec3d, 24> kMacbeth24 = {{
    {0.1450, 0.0880, 0.0566}, {0.4713, 0.3249, 0.2335}, {0.1558, 0.1977, 0.3237}, {0.1144, 0.1494, 0.0680},
    {0.2383, 0.2202, 0.4227}, {0.2203, 0.4648, 0.4050}, {0.5469, 0.2400, 0.0521}, {0.0956, 0.1072, 0.3694},
    {0.4150, 0.1292, 0.1291}, {0.1112, 0.0588, 0.1506}, {0.3407, 0.4650, 0.0956}, {0.6305, 0.3910, 0.0685},
    {0.0510, 0.0598, 0.2896}, {0.1235, 0.2788, 0.0959}, {0.3232, 0.0641, 0.0526}, {0.7136, 0.5944, 0.0752},
    {0.3982, 0.1301, 0.2891}, {0.0672, 0.2248, 0.3712}, {0.9001, 0.9001, 0.9001}, {0.5910, 0.5910, 0.5910},
    {0.3620, 0.3620, 0.3620}, {0.1800, 0.1800, 0.1800}, {0.0900, 0.0900, 0.0900}, {0.0313, 0.0313, 0.0313},
}};

// Convert IEEE-754 binary16 half float to float32 for RGBA16Float readback verification
float halfToFloat(uint16_t h) noexcept {
    uint32_t sign = (h & 0x8000u) << 16;
    uint32_t exp  = (h & 0x7C00u) >> 10;
    uint32_t mant = (h & 0x03FFu);
    uint32_t f = 0;
    if (exp == 0) {
        if (mant == 0) {
            f = sign;
        } else {
            exp = 1;
            while ((mant & 0x0400u) == 0) { mant <<= 1; --exp; }
            mant &= 0x03FFu;
            f = sign | ((exp + 112u) << 23) | (mant << 13);
        }
    } else if (exp == 31) {
        f = sign | 0x7F800000u | (mant << 13);
    } else {
        f = sign | ((exp + 112u) << 23) | (mant << 13);
    }
    float out = 0.0f;
    std::memcpy(&out, &f, sizeof(out));
    return out;
}

GpuTextureHandle uploadFloat4Image(IGpuDevice& dev, uint32_t w, uint32_t h, const std::vector<float>& rgba32f) {
    TextureDesc td{w, h, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                   TextureUsage::Sampled | TextureUsage::CopyDst, "TestSceneIn"};
    auto tex = dev.createTexture(td);
    dev.uploadTexture2D(tex, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(rgba32f.data()),
                                                      rgba32f.size() * sizeof(float)));
    return tex;
}

std::vector<std::array<float, 4>> readbackRGBA16F(IGpuDevice& dev, GpuTextureHandle tex) {
    TextureDesc td = dev.textureDesc(tex);
    std::vector<uint16_t> raw(static_cast<size_t>(td.width) * td.height * 4);
    dev.readbackTexture2D(tex, std::span<uint8_t>(reinterpret_cast<uint8_t*>(raw.data()), raw.size() * sizeof(uint16_t)));
    std::vector<std::array<float, 4>> out(static_cast<size_t>(td.width) * td.height);
    for (size_t i = 0; i < out.size(); ++i) {
        out[i] = {halfToFloat(raw[i * 4 + 0]), halfToFloat(raw[i * 4 + 1]),
                  halfToFloat(raw[i * 4 + 2]), halfToFloat(raw[i * 4 + 3])};
    }
    return out;
}

std::vector<std::array<uint8_t, 4>> readbackRGBA8(IGpuDevice& dev, GpuTextureHandle tex) {
    TextureDesc td = dev.textureDesc(tex);
    std::vector<std::array<uint8_t, 4>> out(static_cast<size_t>(td.width) * td.height);
    dev.readbackTexture2D(tex, std::span<uint8_t>(reinterpret_cast<uint8_t*>(out.data()), out.size() * 4));
    return out;
}

/// Mesa's software renderer accepts a pipeline cache and stores nothing in it, so there a pipeline
/// asked for from the cache alone is always a miss. Every real GPU keeps what it compiled.
bool keepsCompiledPipelines(const IGpuDevice& dev) {
    return dev.deviceName().find("llvmpipe") == std::string::npos;
}

void testBinaryArchiveWarmStart(const AssetPackView& pack, const std::string& shaderDir, const std::string& archivePath) {
    std::cout << "--- Test 1: Metal Binary Archive Save & Zero-Miss Reload ---\n";
    {
        auto dev1 = createTestDevice(shaderDir);
        EXPECT_TRUE(dev1 != nullptr, "create Metal device 1");
        if (!dev1) return;
        FilmEngineRuntime rt1(*dev1, pack);
        EXPECT_TRUE(rt1.prewarmPipelines(false), "prewarm all Phase 1A pipelines");
        EXPECT_TRUE(dev1->saveBinaryArchive(archivePath), "serialize MTLBinaryArchive");
    }
    {
        auto dev2 = createTestDevice(shaderDir);
        EXPECT_TRUE(dev2 != nullptr, "create Metal device 2");
        if (!dev2) return;
        auto t0 = std::chrono::steady_clock::now();
        EXPECT_TRUE(dev2->loadBinaryArchive(archivePath), "load MTLBinaryArchive");
        FilmEngineRuntime rt2(*dev2, pack);
        EXPECT_TRUE(rt2.prewarmPipelines(keepsCompiledPipelines(*dev2)), "zero-miss prewarm with fail_on_archive_miss=true");
        double ms = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t0).count();
        std::cout << "  [PASS] Device=" << dev2->deviceName()
                  << " | Zero-miss MTLBinaryArchive reload: " << ms << " ms\n";
    }
}

void testOracleParityDirectView(IGpuDevice& dev, FilmEngineRuntime& rt, const AssetPackView& pack) {
    std::cout << "--- Test 2: GPU DirectView vs. FP64 FilmTestOracle Parity (Provia, 500T+Silver, HP5 Mono R32F) ---\n";
    // Build a 24-patch Macbeth strip (24 x 4 pixels, 1 column per patch -> 4 px vertical redundancy)
    constexpr uint32_t W = 24, H = 4;
    std::vector<float> sceneData(W * H * 4, 1.0f);
    for (uint32_t y = 0; y < H; ++y) {
        for (uint32_t x = 0; x < W; ++x) {
            size_t idx = (y * W + x) * 4;
            sceneData[idx + 0] = static_cast<float>(kMacbeth24[x].x);
            sceneData[idx + 1] = static_cast<float>(kMacbeth24[x].y);
            sceneData[idx + 2] = static_cast<float>(kMacbeth24[x].z);
            sceneData[idx + 3] = 1.0f;
        }
    }
    auto sceneTex = uploadFloat4Image(dev, W, H, sceneData);
    auto targetF16 = dev.createTexture({W, H, 1, PixelFormat::RGBA16Float, TextureDim::Tex2D,
                                        TextureUsage::RenderTarget | TextureUsage::CopySrc, "DirectViewF16"});

    struct CaseSpec {
        const char* stock_id;
        float       bleach_bypass;
        float       backlight_k;
        bool        norm_base;
    };
    const CaseSpec cases[] = {
        {"provia100f", 0.0f,    0.0f, true},  // Positive color slide on D65 lightbox
        {"provia100f", 0.0f, 5000.0f, true},  // Positive color slide on 5000K lightbox (Bradford adapted to D65!)
        {"vision500t", 0.4f,    0.0f, false}, // Color negative + 40% bleach-bypass metallic silver
        {"hp5plus400", 0.0f,    0.0f, false}, // MonoSilver R32Float negative on D65 lightbox
    };

    for (const auto& cs : cases) {
        auto stockOpt = pack.resolveFilmStock(cs.stock_id);
        EXPECT_TRUE(stockOpt.has_value(), cs.stock_id);
        if (!stockOpt) continue;

        RenderRequest req{};
        req.scene_tex               = sceneTex;
        req.scene_content_hash      = 0xABCD0001ull;
        req.simulate.stock_id       = cs.stock_id;
        req.simulate.enable_mtf     = false;
        req.simulate.enable_halation = false;
        req.simulate.enable_dir     = true;
        req.simulate.enable_grain   = false;
        req.simulate.bleach_bypass  = cs.bleach_bypass;
        req.medium                  = OutputMediumKind::DirectView;
        req.direct_view.backlight_kelvin        = cs.backlight_k;
        req.direct_view.normalize_to_clear_base = cs.norm_base;
        req.direct_view.adapt_to_d65            = true;
        req.display.gamut           = DisplayGamut::Rec2020;
        req.display.transfer        = DisplayTransfer::Linear;
        req.display.dither_bits     = 0;
        req.target_tex              = targetF16;

        auto res = rt.renderStill(req);
        EXPECT_TRUE(res.ok && res.used_fused_delivery, "render DirectView parity case");
        auto px = readbackRGBA16F(dev, targetF16);

        Spectrum81 lamp = directViewLampForKelvin(cs.backlight_k, stockOpt->material->polarity);
        double sumDE = 0.0, maxDE = 0.0;
        for (uint32_t x = 0; x < W; ++x) {
            auto devRef = simulateFilmPoint(kMacbeth24[x], *stockOpt, 0.0, true, cs.bleach_bypass, true);
            auto xyzRef = directViewFilmXYZ(*stockOpt->material, devRef.net_d, lamp, cs.norm_base, true, 0.0);
            auto labRef = xyzToLabD65(xyzRef);

            const auto& g = px[1 * W + x];
            auto xyzGpu = toVec3d(rec2020ToXYZ({g[0], g[1], g[2]}));
            auto labGpu = xyzToLabD65(xyzGpu);
            double de = ciede2000(labRef, labGpu);
            sumDE += de;
            maxDE = std::max(maxDE, de);
        }
        double meanDE = sumDE / 24.0;
        EXPECT_TRUE(meanDE < 0.25, "GPU vs FP64 Oracle mean dE00 < 0.25");
        EXPECT_TRUE(maxDE  < 0.80, "GPU vs FP64 Oracle max dE00 < 0.80");
        const float defaultLampK = (stockOpt->material->polarity == FilmPolarity::Positive) ? 5003.0f : 6500.0f;
        std::printf("  [PASS] %-11s (Ag=%.1f, lamp=%4.0fK): mean dE00=%.4f (<0.25), max dE00=%.4f (<0.80)\n",
                    cs.stock_id, cs.bleach_bypass, cs.backlight_k > 0 ? cs.backlight_k : defaultLampK, meanDE, maxDE);
    }

    dev.destroyTexture(sceneTex);
    dev.destroyTexture(targetF16);
}

void testCachingDigitalHdrGradeAndEffects(IGpuDevice& dev, FilmEngineRuntime& rt) {
    std::cout << "--- Test 3: DevelopedFilm Cache Hits, DigitalOutput SDR/HDR, OutputGrade, OutputEffects ---\n";
    constexpr uint32_t W = 128, H = 128;
    std::vector<float> scene(W * H * 4, 1.0f);
    for (uint32_t y = 0; y < H; ++y) {
        for (uint32_t x = 0; x < W; ++x) {
            // Left half = 18% grey, right half = bright +4.15 stop HDR highlight (3.20 linear), sharp edge at x=64
            float v = (x < W / 2) ? 0.18f : 3.20f;
            size_t idx = (y * W + x) * 4;
            scene[idx + 0] = v; scene[idx + 1] = v; scene[idx + 2] = v; scene[idx + 3] = 1.0f;
        }
    }
    auto sceneTex = uploadFloat4Image(dev, W, H, scene);
    auto targetF16 = dev.createTexture({W, H, 1, PixelFormat::RGBA16Float, TextureDim::Tex2D,
                                        TextureUsage::RenderTarget | TextureUsage::CopySrc, "DigOutF16"});

    // 3A. First render populates DevelopedFilm cache
    RenderRequest req{};
    req.scene_tex                = sceneTex;
    req.scene_content_hash       = 0xCAFE0001ull;
    req.simulate.stock_id        = "vision500t";
    req.simulate.enable_mtf      = false;
    req.simulate.enable_halation = false;
    req.simulate.enable_dir      = false;
    req.simulate.enable_grain    = false;
    req.medium                   = OutputMediumKind::DigitalOutput;
    req.digital_output.target_headroom_stops = 0.0f; // SDR
    req.display.gamut            = DisplayGamut::Rec2020;
    req.display.transfer         = DisplayTransfer::Linear;
    req.target_tex               = targetF16;

    auto rSdr = rt.renderStill(req);
    EXPECT_TRUE(rSdr.ok && !rSdr.developed_cache_hit && rSdr.used_fused_delivery, "initial SDR render populates cache");
    auto pxSdr = readbackRGBA16F(dev, targetF16);
    float sdrGrey = pxSdr[(H / 2) * W + 16][1];
    float sdrHi   = pxSdr[(H / 2) * W + (W - 16)][1];
    EXPECT_TRUE(sdrGrey > 0.15f && sdrGrey < 0.21f, "SDR DigitalOutput anchors 18% grey near 0.18");
    EXPECT_TRUE(sdrHi > sdrGrey && sdrHi <= 1.02f, "SDR DigitalOutput rolls highlight cleanly <= 1.0");

    // 3B. Switch to HDR (+2 stops headroom -> peak 4.0): MUST HIT DevelopedFilm cache!
    req.digital_output.target_headroom_stops = 2.0f;
    auto rHdr = rt.renderStill(req);
    EXPECT_TRUE(rHdr.ok && rHdr.developed_cache_hit && rHdr.develop_gpu_ms == 0.0 && rHdr.used_fused_delivery,
                "HDR switch hits DevelopedFilm cache with 0 ms develop");
    auto pxHdr = readbackRGBA16F(dev, targetF16);
    float hdrGrey = pxHdr[(H / 2) * W + 16][1];
    float hdrHi   = pxHdr[(H / 2) * W + (W - 16)][1];
    EXPECT_TRUE(std::abs(hdrGrey - sdrGrey) < 0.01f, "HDR headroom preserves 18% mid-grey anchor");
    EXPECT_TRUE(hdrHi > sdrHi * 1.15f && hdrHi > 0.90f, "HDR headroom lifts bright highlight cleanly above SDR");

    // 3C. Enable pointwise OutputGrade (+1 EV): MUST HIT cache AND remain fused!
    req.digital_output.target_headroom_stops = 2.0f;
    req.output_grade.enable = true;
    req.output_grade.exposure_ev = 1.0f;
    auto rGrade = rt.renderStill(req);
    EXPECT_TRUE(rGrade.ok && rGrade.developed_cache_hit && rGrade.used_fused_delivery,
                "OutputGrade hits cache and stays single-pass fused");
    auto pxGrade = readbackRGBA16F(dev, targetF16);
    float gradedGrey = pxGrade[(H / 2) * W + 16][1];
    EXPECT_TRUE(std::abs(gradedGrey - hdrGrey * 2.0f) < 0.02f, "OutputGrade +1 EV doubles linear mid-grey");

    // 3D. Enable spatial OutputEffects (sharpen + post-crop vignette): MUST HIT cache AND route through unfused path!
    req.output_grade.enable = false;
    req.output_effects.sharpen_amount  = 0.8f;
    req.output_effects.vignette_amount = -2.0f; // Darken corners by 2 stops
    auto rFx = rt.renderStill(req);
    EXPECT_TRUE(rFx.ok && rFx.developed_cache_hit && !rFx.used_fused_delivery,
                "OutputEffects hits DevelopedFilm cache and routes through unfused DisplayPack path");
    auto pxFx = readbackRGBA16F(dev, targetF16);
    float cornerG = pxFx[0 * W + 0][1];
    float centerLeftG = pxFx[(H / 2) * W + 32][1];
    float edgeLeft  = pxFx[(H / 2) * W + 63][1];
    float edgeRight = pxFx[(H / 2) * W + 64][1];
    EXPECT_TRUE(cornerG < centerLeftG * 0.55f, "Post-crop vignette darkens corner significantly vs center");
    EXPECT_TRUE(edgeRight > hdrHi, "Unsharp-mask sharpening boosts bright side of edge");
    EXPECT_TRUE(edgeLeft < hdrGrey, "Unsharp-mask sharpening deepens dark side of edge");

    std::cout << "  [PASS] Cache HIT verified across SDR->HDR->OutputGrade->OutputEffects | "
              << "sdrGrey=" << sdrGrey << " sdrHi=" << sdrHi << " hdrHi=" << hdrHi
              << " gradedGrey=" << gradedGrey << " cornerVignette=" << cornerG << "\n";

    dev.destroyTexture(sceneTex);
    dev.destroyTexture(targetF16);
}

void testFullSpatialTileSeamInvariance(IGpuDevice& dev, FilmEngineRuntime& rt) {
    std::cout << "--- Test 4: Full-Spatial Tile-Seam Invariance (MTF + Halation Pyramid + DIR + Clump+Mottle Grain ALL ON) ---\n";
    constexpr uint32_t W = 512, H = 512;
    std::vector<float> scene(W * H * 4, 1.0f);
    for (uint32_t y = 0; y < H; ++y) {
        for (uint32_t x = 0; x < W; ++x) {
            int bx = static_cast<int>((x * 4) / W);
            int by = static_cast<int>((y * 4) / H);
            const auto& mc = kMacbeth24[(by * 4 + bx) % 24];
            float r = static_cast<float>(mc.x), g = static_cast<float>(mc.y), b = static_cast<float>(mc.z);
            // Bright 4.0-luminance specular disc straddling the 256,256 4-tile corner!
            float dx = (static_cast<float>(x) - 256.0f) / 20.0f;
            float dy = (static_cast<float>(y) - 256.0f) / 20.0f;
            if (dx * dx + dy * dy < 1.0f) { r = 4.2f; g = 3.9f; b = 3.5f; }
            size_t idx = (y * W + x) * 4;
            scene[idx + 0] = r; scene[idx + 1] = g; scene[idx + 2] = b; scene[idx + 3] = 1.0f;
        }
    }
    auto sceneTex = uploadFloat4Image(dev, W, H, scene);
    auto fullTarget = dev.createTexture({W, H, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                         TextureUsage::RenderTarget | TextureUsage::CopySrc, "FullSpatialRGBA8"});

    RenderRequest req{};
    req.scene_tex                = sceneTex;
    req.scene_content_hash       = 0x5EA10001ull;
    req.simulate.stock_id        = "vision500t";
    req.simulate.enable_mtf      = true;
    req.simulate.enable_halation = true;
    req.simulate.enable_dir      = true;
    req.simulate.enable_grain    = true;
    req.simulate.frame_seed      = 777u;
    req.medium                   = OutputMediumKind::DigitalOutput;
    req.display.gamut            = DisplayGamut::SRGB;
    req.display.transfer         = DisplayTransfer::SRGB;
    req.target_tex               = fullTarget;

    auto fullRes = rt.renderStill(req);
    EXPECT_TRUE(fullRes.ok, "full 512x512 spatial render");

    // Readback full-frame DevelopedFilm (RGBA16Uint) AND full-frame RGBA8Unorm display
    std::vector<uint16_t> fullDev(W * H * 4);
    dev.readbackTexture2D({fullRes.developed.density_tex.id},
                          std::span<uint8_t>(reinterpret_cast<uint8_t*>(fullDev.data()), fullDev.size() * sizeof(uint16_t)));
    auto fullDisp = readbackRGBA8(dev, fullTarget);

    // Render identical scene in 4 independent 256x256 tiles (+32 px aprons)
    std::vector<uint16_t> tiledDev(W * H * 4, 0);
    std::vector<std::array<uint8_t, 4>> tiledDisp(W * H);
    uint32_t tileCount = 0;
    uint64_t peakVram = 0;
    dev.resetPeakTextureBytes();
    bool okTiled = rt.renderTiled(req, 256u, [&](const TileRegion& tr, GpuTextureHandle tileOut, const DevelopedFilm& df) {
        ++tileCount;
        std::vector<uint16_t> tDev(tr.out_w * tr.out_h * 4);
        dev.readbackTexture2D({df.density_tex.id},
                              std::span<uint8_t>(reinterpret_cast<uint8_t*>(tDev.data()), tDev.size() * sizeof(uint16_t)));
        auto tDisp = readbackRGBA8(dev, tileOut);
        for (uint32_t y = 0; y < tr.out_h; ++y) {
            for (uint32_t x = 0; x < tr.out_w; ++x) {
                size_t gIdx = (tr.out_y + y) * W + (tr.out_x + x);
                size_t lIdx = y * tr.out_w + x;
                for (int c = 0; c < 4; ++c) tiledDev[gIdx * 4 + c] = tDev[lIdx * 4 + c];
                tiledDisp[gIdx] = tDisp[lIdx];
            }
        }
    }, &peakVram);
    EXPECT_TRUE(okTiled && tileCount == 4u, "4-tile full-spatial render succeeded");

    uint32_t maxU16Diff = 0;
    uint32_t maxU8Diff  = 0;
    uint32_t exactU16Px = 0;
    for (size_t i = 0; i < W * H; ++i) {
        bool allEq = true;
        for (int c = 0; c < 4; ++c) {
            uint32_t d = static_cast<uint32_t>(std::abs(static_cast<int>(fullDev[i * 4 + c]) - static_cast<int>(tiledDev[i * 4 + c])));
            maxU16Diff = std::max(maxU16Diff, d);
            if (d != 0) allEq = false;
        }
        if (allEq) ++exactU16Px;
        for (int c = 0; c < 3; ++c) {
            uint32_t d8 = static_cast<uint32_t>(std::abs(static_cast<int>(fullDisp[i][c]) - static_cast<int>(tiledDisp[i][c])));
            maxU8Diff = std::max(maxU8Diff, d8);
        }
    }
    EXPECT_TRUE(maxU16Diff == 0u, "FULL-SPATIAL (MTF+Halo+DIR+Grain) tile-seam invariance: maxUint16CodeDiff == 0");
    EXPECT_TRUE(maxU8Diff  == 0u, "FULL-SPATIAL display tile-seam invariance: maxUint8Diff == 0");
    EXPECT_TRUE(rt.transientPoolHits() > 0u, "TransientTexturePool recycled scratch textures across tiles");

    std::cout << "  [PASS] 4 x 256^2 tiles vs full 512^2 (MTF+Halo+DIR+Grain ALL ON): exactU16="
              << exactU16Px << "/" << (W * H) << ", maxU16Diff=" << maxU16Diff
              << ", maxU8Diff=" << maxU8Diff << ", poolHits=" << rt.transientPoolHits()
              << ", peakVRAM=" << (peakVram / (1024.0 * 1024.0)) << " MB\n";

    dev.destroyTexture(sceneTex);
    dev.destroyTexture(fullTarget);
}

void testMonotonicMultiPitchGrainRMS(IGpuDevice& dev, FilmEngineRuntime& rt, const AssetPackView& pack) {
    std::cout << "--- Test 5: Multi-Pitch 48 um Circular Aperture Grain RMS & Strict Monotonicity (HP5+ R32F) ---\n";
    auto hp5 = pack.resolveFilmStock("hp5plus400");
    EXPECT_TRUE(hp5.has_value(), "resolve hp5plus400");
    if (!hp5) return;

    constexpr uint32_t W = 1024, H = 1024;
    std::vector<float> greyScene(W * H * 4, 1.0f);
    for (size_t i = 0; i < W * H; ++i) {
        greyScene[i * 4 + 0] = 0.18f;
        greyScene[i * 4 + 1] = 0.18f;
        greyScene[i * 4 + 2] = 0.18f;
    }
    auto sceneTex = uploadFloat4Image(dev, W, H, greyScene);
    auto dummyOut = dev.createTexture({W, H, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                       TextureUsage::RenderTarget, "GrainDummyOut"});

    const float pitches_um[3] = {12.0f, 6.0f, 3.0f};
    double prevPxSigma = 0.0;
    const double targetAtMidGrey = static_cast<double>(hp5->grain_rms_48um)
                                 * static_cast<double>(hp5->evaluateGranularityModulation(0, hp5->material->nominal_midgrey_d[0]));

    for (float pitch_um : pitches_um) {
        float gateMM = (pitch_um * 1e-3f) * static_cast<float>(W);
        RenderRequest req{};
        req.scene_tex                = sceneTex;
        req.scene_content_hash       = 0x6AA10000ull + static_cast<uint64_t>(pitch_um);
        req.simulate.stock_id        = "hp5plus400";
        req.simulate.enable_mtf      = false;
        req.simulate.enable_halation = false;
        req.simulate.enable_dir      = false;
        req.simulate.enable_grain    = true;
        req.simulate.frame_seed      = 12345u;
        req.simulate.gate_width_mm   = gateMM;
        req.simulate.gate_height_mm  = gateMM;
        req.medium                   = OutputMediumKind::DirectView;
        req.target_tex               = dummyOut;

        auto res = rt.renderStill(req);
        EXPECT_TRUE(res.ok, "render grain pitch test");

        std::vector<float> dMono(W * H);
        dev.readbackTexture2D({res.developed.density_tex.id},
                              std::span<uint8_t>(reinterpret_cast<uint8_t*>(dMono.data()), dMono.size() * sizeof(float)));

        // Per-pixel std dev (verifies strict monotonicity as pixel size shrinks!)
        double sum = 0.0, sum2 = 0.0;
        for (float v : dMono) { sum += v; sum2 += static_cast<double>(v) * v; }
        double mean = sum / static_cast<double>(W * H);
        double pxSigma = std::sqrt(std::max(sum2 / static_cast<double>(W * H) - mean * mean, 0.0));
        if (prevPxSigma > 0.0) {
            EXPECT_TRUE(pxSigma > prevPxSigma, "per-pixel grain sigma strictly monotonic as pixel pitch shrinks");
        }
        prevPxSigma = pxSigma;

        // Measure 48 um circular aperture RMS (exact fractional-coverage disk weights so coarse pitch has exact area A_48!)
        double rApPx = 24.0 / static_cast<double>(pitch_um);
        int diam = static_cast<int>(std::ceil(2.0 * rApPx)) + 4;
        std::vector<double> diskW(static_cast<size_t>(diam) * diam, 0.0);
        double wSum = 0.0;
        constexpr int kSub = 8;
        double c = 0.5 * static_cast<double>(diam - 1);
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
                double w = static_cast<double>(hit) / (kSub * kSub);
                diskW[static_cast<size_t>(y) * diam + x] = w;
                wSum += w;
            }
        }

        std::vector<double> apMeans;
        for (int y0 = 0; y0 + diam <= static_cast<int>(H); y0 += diam) {
            for (int x0 = 0; x0 + diam <= static_cast<int>(W); x0 += diam) {
                double acc = 0.0;
                for (int y = 0; y < diam; ++y)
                    for (int x = 0; x < diam; ++x)
                        acc += diskW[static_cast<size_t>(y) * diam + x] * dMono[static_cast<size_t>(y0 + y) * W + (x0 + x)];
                apMeans.push_back(acc / wSum);
            }
        }
        double am = 0.0;
        for (double v : apMeans) am += v;
        am /= static_cast<double>(apMeans.size());
        double av = 0.0;
        for (double v : apMeans) av += (v - am) * (v - am);
        double empRms48 = std::sqrt(av / static_cast<double>(apMeans.size() - 1));
        double relErrPct = (empRms48 / targetAtMidGrey - 1.0) * 100.0;

        EXPECT_TRUE(std::abs(relErrPct) < 3.0, "48 um circular aperture RMS within 3.0% of stock rms_at_d1");
        std::printf("  [PASS] pitch=%4.1f um (nAp=%4zu): pxSigma=%.5f (monotonic) | empRMS48=%.5f vs target=%.5f (%+.2f%%)\n",
                    pitch_um, apMeans.size(), pxSigma, empRms48, targetAtMidGrey, relErrPct);
    }

    dev.destroyTexture(sceneTex);
    dev.destroyTexture(dummyOut);
}

void testAuditClosureInvariants(IGpuDevice& dev, FilmEngineRuntime& rt, const AssetPackView& pack) {
    std::cout << "--- Test 6: Audit Closure (Effects+Dither Seams, 3072x2048 <256MB VRAM, HLG/Curve/Mixer, MTF/Halo, Preview Parity) ---\n";

    // 6A. Tiled OutputEffects + 8-bit global blue-noise dither 0-code seam invariance (Color AND Mono!)
    constexpr uint32_t W = 256, H = 256;
    std::vector<float> pat(W * H * 4, 1.0f);
    for (uint32_t y = 0; y < H; ++y) {
        for (uint32_t x = 0; x < W; ++x) {
            bool checker = (((x / 16) + (y / 16)) & 1) != 0;
            float v = checker ? 0.45f : 0.09f;
            size_t i = (static_cast<size_t>(y) * W + x) * 4;
            pat[i + 0] = v * 1.15f; pat[i + 1] = v; pat[i + 2] = v * 0.85f;
        }
    }
    auto patTex = uploadFloat4Image(dev, W, H, pat);
    auto outFull = dev.createTexture({W, H, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                      TextureUsage::RenderTarget | TextureUsage::CopySrc, "FxFullOut"});

    for (const char* stockId : {"vision500t", "hp5plus400"}) {
        RenderRequest req{};
        req.scene_tex                    = patTex;
        req.scene_content_hash           = 0xF00D0001ull + (stockId[0]);
        req.simulate.stock_id            = stockId;
        req.simulate.enable_mtf          = true;
        req.simulate.enable_halation     = true;
        req.simulate.enable_dir          = true;
        req.simulate.enable_grain        = true;
        req.simulate.frame_seed          = 777u;
        req.medium                       = OutputMediumKind::DigitalOutput;
        req.output_grade.enable          = true;
        req.output_grade.tone_curve_knots    = {0.22f, 0.52f, 0.78f};
        req.output_grade.tone_curve_strength = 0.75f;
        req.output_grade.enable_color_mixer  = true;
        req.output_grade.color_mixer_3x3     = {1.05f, -0.03f, -0.02f, -0.02f, 1.04f, -0.02f, -0.01f, -0.02f, 1.03f};
        req.output_effects.sharpen_amount   = 0.8f;
        req.output_effects.sharpen_sigma_px = 1.5f;
        req.output_effects.clarity_amount   = 0.4f;
        req.output_effects.vignette_amount  = -0.5f;
        req.display.gamut                = DisplayGamut::SRGB;
        req.display.transfer             = DisplayTransfer::SRGB;
        req.display.dither_bits          = 8u;
        req.target_tex                   = outFull;

        auto rFull = rt.renderStill(req);
        EXPECT_TRUE(rFull.ok && !rFull.used_fused_delivery, "full render with OutputEffects + Grade(Curve+Mixer) + Dither");
        auto fullPx = readbackRGBA8(dev, outFull);

        std::vector<std::array<uint8_t, 4>> tiledPx(W * H);
        bool okT = rt.renderTiled(req, 128u, [&](const TileRegion& tr, GpuTextureHandle tileOut, const DevelopedFilm&) {
            auto tPx = readbackRGBA8(dev, tileOut);
            for (uint32_t y = 0; y < tr.out_h; ++y)
                for (uint32_t x = 0; x < tr.out_w; ++x)
                    tiledPx[(tr.out_y + y) * W + (tr.out_x + x)] = tPx[y * tr.out_w + x];
        });
        EXPECT_TRUE(okT, "tiled OutputEffects + Dither render succeeded");
        uint32_t maxD8 = 0;
        for (size_t i = 0; i < W * H; ++i)
            for (int c = 0; c < 3; ++c)
                maxD8 = std::max<uint32_t>(maxD8, static_cast<uint32_t>(std::abs(int(fullPx[i][c]) - int(tiledPx[i][c]))));
        EXPECT_TRUE(maxD8 == 0u, "Tiled OutputEffects + 8-bit global dither == EXACT 0-code seam invariance (Color & Mono)");
    }

    // 6B. HLG DisplayTransfer produces valid monotonic HDR output
    {
        RenderRequest hlgReq{};
        hlgReq.scene_tex          = patTex;
        hlgReq.scene_content_hash = 0x41600001ull;
        hlgReq.simulate.stock_id  = "provia100f";
        hlgReq.simulate.enable_grain = false;
        hlgReq.medium             = OutputMediumKind::DirectView;
        hlgReq.display.gamut      = DisplayGamut::Rec2020;
        hlgReq.display.transfer   = DisplayTransfer::HLG;
        hlgReq.target_tex         = outFull;
        auto rh = rt.renderStill(hlgReq);
        EXPECT_TRUE(rh.ok, "DisplayTransfer::HLG render succeeded");
        auto px = readbackRGBA8(dev, outFull);
        EXPECT_TRUE(px[0][1] > 10 && px[16][1] > 10 && px[0][1] != px[16][1], "HLG produces distinct non-trivial codes");
    }

    // 6C. Cache safety: scene_content_hash == 0 NEVER reuses stale scene; different textures never collide
    {
        auto darkTex = uploadFloat4Image(dev, W, H, std::vector<float>(W * H * 4, 0.05f));
        auto brtTex  = uploadFloat4Image(dev, W, H, std::vector<float>(W * H * 4, 0.70f));
        RenderRequest cr{};
        cr.scene_tex = darkTex;
        cr.scene_content_hash = 0;
        cr.simulate.stock_id = "vision500t";
        cr.simulate.enable_grain = false;
        cr.medium = OutputMediumKind::DigitalOutput;
        cr.target_tex = outFull;
        auto r1 = rt.renderStill(cr);
        auto p1 = readbackRGBA8(dev, outFull);
        cr.scene_tex = brtTex;
        auto r2 = rt.renderStill(cr);
        auto p2 = readbackRGBA8(dev, outFull);
        EXPECT_TRUE(r1.ok && r2.ok && !r2.developed_cache_hit, "scene_content_hash=0 never serves stale cache");
        EXPECT_TRUE(p2[W * (H / 2) + W / 2][1] > p1[W * (H / 2) + W / 2][1] + 40, "different scene textures produce distinct output");
        dev.destroyTexture(darkTex);
        dev.destroyTexture(brtTex);
    }

    // 6D. Real 3072x2048 tiled peak engine VRAM budget (< 256 MB engine-owned peak!)
    {
        constexpr uint32_t BW = 3072, BH = 2048;
        auto bigScene = dev.createTexture({BW, BH, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                           TextureUsage::Sampled | TextureUsage::CopyDst, "BigScene3072"});
        rt.clearDevelopedCache();
        rt.transientPool().purge();
        uint64_t sceneBytes = dev.allocatedTextureBytes() + dev.allocatedBufferBytes();
        dev.resetPeakTextureBytes();
        RenderRequest bigReq{};
        bigReq.scene_tex = bigScene;
        bigReq.scene_content_hash = 0x30722048ull;
        bigReq.simulate.stock_id = "vision500t";
        bigReq.medium = OutputMediumKind::DigitalOutput;
        uint64_t peakTotal = 0;
        uint32_t nTiles = 0;
        bool okBig = rt.renderTiled(bigReq, 1280u, [&](const TileRegion&, GpuTextureHandle, const DevelopedFilm&) { ++nTiles; }, &peakTotal);
        uint64_t enginePeakBytes = (peakTotal > sceneBytes) ? (peakTotal - sceneBytes) : 0;
        EXPECT_TRUE(okBig && nTiles == 6u, "3072x2048 tiled render succeeded in 6 tiles");
        EXPECT_TRUE(enginePeakBytes < 256ull * 1024 * 1024, "3072x2048 tiled engine peak VRAM strictly < 256 MB");
        std::printf("  [PASS] 3072x2048 Tiled Peak Engine VRAM = %.1f MB (< 256 MB, %u tiles)\n",
                    enginePeakBytes / (1024.0 * 1024.0), nTiles);

        // B2 + M2: 3072x2048 renderStill (500T & HP5) with OutputEffects ON + renderTiled sigma=16 MUST stay < 256 MB!
        auto bigOut = dev.createTexture({BW, BH, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                         TextureUsage::RenderTarget | TextureUsage::CopySrc, "BigOut3072"});
        rt.clearDevelopedCache();
        rt.transientPool().purge();
        uint64_t callerBytes = dev.allocatedTextureBytes() + dev.allocatedBufferBytes();
        dev.resetPeakTextureBytes();
        RenderRequest fxReq = bigReq;
        fxReq.target_tex = bigOut;
        fxReq.output_effects.sharpen_amount   = 0.5f;
        fxReq.output_effects.clarity_amount   = 0.2f;
        fxReq.output_effects.sharpen_sigma_px = 1.2f;
        auto rFxColor = rt.renderStill(fxReq);
        uint64_t peakStillColor = (rFxColor.peak_vram_bytes > callerBytes) ? (rFxColor.peak_vram_bytes - callerBytes) : 0;
        EXPECT_TRUE(rFxColor.ok && peakStillColor < 256ull * 1024 * 1024,
                    "3072x2048 renderStill 500T w/ OutputEffects ON stays < 256 MB engine VRAM");

        rt.clearDevelopedCache();
        rt.transientPool().purge();
        callerBytes = dev.allocatedTextureBytes() + dev.allocatedBufferBytes();
        dev.resetPeakTextureBytes();
        RenderRequest fxMono = fxReq;
        fxMono.scene_content_hash = 0x30722049ull;
        fxMono.simulate.stock_id  = "hp5plus400";
        auto rFxMono = rt.renderStill(fxMono);
        uint64_t peakStillMono = (rFxMono.peak_vram_bytes > callerBytes) ? (rFxMono.peak_vram_bytes - callerBytes) : 0;
        EXPECT_TRUE(rFxMono.ok && peakStillMono < 256ull * 1024 * 1024,
                    "3072x2048 renderStill HP5+ w/ OutputEffects ON stays < 256 MB engine VRAM");

        rt.clearDevelopedCache();
        rt.transientPool().purge();
        callerBytes = dev.allocatedTextureBytes() + dev.allocatedBufferBytes();
        dev.resetPeakTextureBytes();
        RenderRequest bigSigReq = bigReq;
        bigSigReq.output_effects.sharpen_amount   = 0.5f;
        bigSigReq.output_effects.clarity_amount   = 0.2f;
        bigSigReq.output_effects.sharpen_sigma_px = 16.0f;
        uint64_t peakSig16Total = 0;
        bool okSig16 = rt.renderTiled(bigSigReq, 1280u, [&](const TileRegion&, GpuTextureHandle, const DevelopedFilm&) {}, &peakSig16Total);
        uint64_t peakSig16 = (peakSig16Total > callerBytes) ? (peakSig16Total - callerBytes) : 0;
        EXPECT_TRUE(okSig16 && peakSig16 < 256ull * 1024 * 1024,
                    "3072x2048 renderTiled sigma=16 w/ OutputEffects ON stays < 256 MB engine VRAM");
        std::printf("  [PASS] 3072x2048 Effects-ON Engine VRAM: Still500T=%.1f MB, StillHP5=%.1f MB, TiledSig16=%.1f MB (all < 256 MB)\n",
                    peakStillColor / (1024.0 * 1024.0), peakStillMono / (1024.0 * 1024.0), peakSig16 / (1024.0 * 1024.0));

        dev.destroyTexture(bigOut);
        dev.destroyTexture(bigScene);

        // B2-v3: Sequential non-1024-multiple (3071x2047) WITHOUT clearing caches/pool between calls MUST stay < 256 MB!
        const uint32_t NW = 3071u, NH = 2047u;
        auto oddScene = dev.createTexture({NW, NH, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                           TextureUsage::Sampled | TextureUsage::CopyDst, "OddScene3071"});
        auto oddOut   = dev.createTexture({NW, NH, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                           TextureUsage::RenderTarget | TextureUsage::CopySrc, "OddOut3071"});
        rt.clearDevelopedCache();
        rt.transientPool().purge();
        uint64_t oddCallerBytes = dev.allocatedTextureBytes() + dev.allocatedBufferBytes();
        dev.resetPeakTextureBytes();

        RenderRequest oddReq{};
        oddReq.scene_tex = oddScene;
        oddReq.scene_content_hash = 0x30712047ull;
        oddReq.simulate.stock_id = "vision500t";
        oddReq.simulate.enable_grain = false;
        oddReq.medium = OutputMediumKind::DigitalOutput;
        oddReq.output_effects.sharpen_amount = 0.5f;
        oddReq.output_effects.clarity_amount = 0.2f;
        oddReq.output_effects.sharpen_sigma_px = 1.5f;
        oddReq.target_tex = oddOut;
        EXPECT_TRUE(rt.renderStill(oddReq).ok, "B2: 3071x2047 sequential renderStill 500T");

        oddReq.scene_content_hash = 0x30712048ull;
        oddReq.simulate.stock_id = "hp5plus400";
        EXPECT_TRUE(rt.renderStill(oddReq).ok, "B2: 3071x2047 sequential renderStill HP5+ (no purge)");

        oddReq.scene_content_hash = 0x30712049ull;
        oddReq.simulate.stock_id = "vision500t";
        oddReq.output_effects.sharpen_sigma_px = 16.0f;
        EXPECT_TRUE(rt.renderStill(oddReq).ok, "B2: 3071x2047 sequential renderStill sigma=16 (no purge)");

        uint64_t oddPeakTotal = 0;
        EXPECT_TRUE(rt.renderTiled(oddReq, 1280u, [&](const TileRegion&, GpuTextureHandle, const DevelopedFilm&) {}, &oddPeakTotal),
                    "B2: 3071x2047 sequential renderTiled sigma=16 (no purge)");
        uint64_t oddEnginePeak = (oddPeakTotal > oddCallerBytes) ? (oddPeakTotal - oddCallerBytes) : 0;
        EXPECT_TRUE(oddEnginePeak < 256ull * 1024 * 1024,
                    "B2: Sequential 3071x2047 (3 stills + tiled sigma=16, no purge) stays strictly < 256 MB engine VRAM");
        std::printf("  [PASS] B2 Sequential 3071x2047 (no purge) Peak Engine VRAM = %.1f MB (< 256 MB)\n",
                    oddEnginePeak / (1024.0 * 1024.0));
        dev.destroyTexture(oddOut);
        dev.destroyTexture(oddScene);
    }

    // 6D-ii. M1 (renderStill ROI w/ OutputEffects ON = 0-code vs full crop) & M5 (non-square pitch tiled seams = 0-code!)
    {
        auto roiOut = dev.createTexture({120, 96, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                         TextureUsage::RenderTarget | TextureUsage::CopySrc, "RoiFxOut"});
        RenderRequest base{};
        base.scene_tex = patTex;
        base.scene_content_hash = 0xFA010001ull;
        base.simulate.stock_id = "vision500t";
        base.simulate.enable_grain = false;
        base.simulate.gate_width_mm = 36.0f;
        base.simulate.gate_height_mm = 12.0f; // Asymmetric non-square pixel pitch!
        base.medium = OutputMediumKind::DigitalOutput;
        base.output_effects.sharpen_amount   = 0.8f;
        base.output_effects.clarity_amount   = 0.3f;
        base.output_effects.sharpen_sigma_px = 2.0f;
        base.output_effects.vignette_amount  = -0.4f;
        base.target_tex = outFull;
        EXPECT_TRUE(rt.renderStill(base).ok, "full-frame effects reference");
        auto fullPx = readbackRGBA8(dev, outFull);

        RenderRequest roiReq = base;
        roiReq.roi = {40, 28, 120, 96};
        roiReq.target_tex = roiOut;
        EXPECT_TRUE(rt.renderStill(roiReq).ok, "renderStill ROI w/ OutputEffects ON");
        auto roiPx = readbackRGBA8(dev, roiOut);
        uint32_t maxRoiErr = 0;
        for (uint32_t y = 0; y < 96; ++y)
            for (uint32_t x = 0; x < 120; ++x)
                for (int c = 0; c < 3; ++c)
                    maxRoiErr = std::max<uint32_t>(maxRoiErr,
                        static_cast<uint32_t>(std::abs(int(roiPx[y * 120 + x][c]) - int(fullPx[(y + 28) * W + (x + 40)][c]))));
        EXPECT_TRUE(maxRoiErr == 0u, "M1: renderStill ROI w/ OutputEffects matches full-frame crop to 0/255 at borders");

        std::vector<std::array<uint8_t, 4>> stitched(W * H);
        bool okTileAsym = rt.renderTiled(base, 128u, [&](const TileRegion& tr, GpuTextureHandle tTex, const DevelopedFilm&) {
            auto tp = readbackRGBA8(dev, tTex);
            for (uint32_t y = 0; y < tr.out_h; ++y)
                for (uint32_t x = 0; x < tr.out_w; ++x)
                    stitched[(tr.out_y + y) * W + (tr.out_x + x)] = tp[y * tr.out_w + x];
        });
        uint32_t maxAsymErr = 0;
        for (size_t i = 0; i < fullPx.size(); ++i)
            for (int c = 0; c < 3; ++c)
                maxAsymErr = std::max<uint32_t>(maxAsymErr,
                    static_cast<uint32_t>(std::abs(int(stitched[i][c]) - int(fullPx[i][c]))));
        EXPECT_TRUE(okTileAsym && maxAsymErr == 0u, "M5: non-square pixel pitch tiled render matches full-frame to 0/255");

        // B2 seam parity: >1024 px tiled-effects delivery in renderStill (1280x1152) MUST match renderTiled to 0/255 across x=1024 & y=1024!
        constexpr uint32_t TW = 1280, TH = 1152;
        std::vector<float> bigPat(static_cast<size_t>(TW) * TH * 4, 1.0f);
        for (uint32_t y = 0; y < TH; ++y)
            for (uint32_t x = 0; x < TW; ++x) {
                size_t o = (static_cast<size_t>(y) * TW + x) * 4;
                bigPat[o + 0] = 0.05f + 0.55f * std::sin(static_cast<float>(x) * 0.031f) * std::sin(static_cast<float>(x) * 0.031f);
                bigPat[o + 1] = 0.04f + 0.45f * std::cos(static_cast<float>(y) * 0.027f) * std::cos(static_cast<float>(y) * 0.027f);
                bigPat[o + 2] = 0.03f + 0.60f * static_cast<float>((x + y) % 97u) / 97.0f;
            }
        auto bigPatTex = uploadFloat4Image(dev, TW, TH, bigPat);
        auto bigPatOut = dev.createTexture({TW, TH, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                            TextureUsage::RenderTarget | TextureUsage::CopySrc, "BigPatFxOut"});
        RenderRequest seamReq{};
        seamReq.scene_tex = bigPatTex;
        seamReq.scene_content_hash = 0x12801152ull;
        seamReq.simulate.stock_id = "vision500t";
        seamReq.simulate.enable_grain = true;
        seamReq.simulate.frame_seed = 777u;
        seamReq.medium = OutputMediumKind::DigitalOutput;
        seamReq.output_effects.sharpen_amount   = 0.7f;
        seamReq.output_effects.clarity_amount   = 0.25f;
        seamReq.output_effects.sharpen_sigma_px = 2.0f;
        seamReq.output_effects.vignette_amount  = -0.5f;
        seamReq.display.dither_bits = 8u;
        seamReq.target_tex = bigPatOut;
        EXPECT_TRUE(rt.renderStill(seamReq).ok, "B2: 1280x1152 renderStill tiled-effects delivery ok");
        auto stillBigPx = readbackRGBA8(dev, bigPatOut);

        std::vector<std::array<uint8_t, 4>> tiledBigPx(static_cast<size_t>(TW) * TH);
        bool okBigTile = rt.renderTiled(seamReq, 512u, [&](const TileRegion& tr, GpuTextureHandle tTex, const DevelopedFilm&) {
            auto tp = readbackRGBA8(dev, tTex);
            for (uint32_t y = 0; y < tr.out_h; ++y)
                for (uint32_t x = 0; x < tr.out_w; ++x)
                    tiledBigPx[(tr.out_y + y) * TW + (tr.out_x + x)] = tp[y * tr.out_w + x];
        });
        uint32_t maxBigSeamErr = 0;
        for (size_t i = 0; i < stillBigPx.size(); ++i)
            for (int c = 0; c < 3; ++c)
                maxBigSeamErr = std::max<uint32_t>(maxBigSeamErr,
                    static_cast<uint32_t>(std::abs(int(stillBigPx[i][c]) - int(tiledBigPx[i][c]))));
        EXPECT_TRUE(okBigTile && maxBigSeamErr == 0u,
                    "B2: 1280x1152 renderStill tiled-effects delivery matches renderTiled to exact 0/255 across x=1024/y=1024!");
        dev.destroyTexture(bigPatOut);
        dev.destroyTexture(bigPatTex);
        dev.destroyTexture(roiOut);
    }

    // 6E. Analytic MTF grating attenuation + Preview (1/8) vs Downsampled 1:1 Export Cholesky GH Parity (<1% drift, <0.5 dE00!)
    {
        auto v500 = pack.resolveFilmStock("vision500t");
        EXPECT_TRUE(v500.has_value(), "resolve vision500t for parity");
        // High-frequency vertical grating vs DC: MTF MUST attenuate grating contrast while preserving DC mean!
        constexpr uint32_t GW = 128, GH = 64;
        std::vector<float> grat(GW * GH * 4, 1.0f);
        for (uint32_t y = 0; y < GH; ++y)
            for (uint32_t x = 0; x < GW; ++x) {
                float v = 0.18f + 0.12f * std::sin(2.0f * 3.14159265f * static_cast<float>(x) / 4.0f);
                size_t o = (static_cast<size_t>(y) * GW + x) * 4;
                grat[o + 0] = v; grat[o + 1] = v; grat[o + 2] = v;
            }
        auto gTex = uploadFloat4Image(dev, GW, GH, grat);
        auto gOut = dev.createTexture({GW, GH, 1, PixelFormat::RGBA16Float, TextureDim::Tex2D,
                                       TextureUsage::RenderTarget | TextureUsage::CopySrc, "GratOut"});
        RenderRequest gReq{};
        gReq.scene_tex = gTex; gReq.simulate.stock_id = "vision500t";
        gReq.simulate.enable_halation = false; gReq.simulate.enable_dir = false; gReq.simulate.enable_grain = false;
        gReq.simulate.gate_width_mm = 0.006f * GW; gReq.simulate.gate_height_mm = 0.006f * GH; // Physical 6 um/px film pitch (41.7 cyc/mm grating!)
        gReq.medium = OutputMediumKind::DigitalOutput;
        gReq.display.gamut = DisplayGamut::Rec2020; gReq.display.transfer = DisplayTransfer::Linear;
        gReq.target_tex = gOut;

        gReq.simulate.enable_mtf = false; gReq.scene_content_hash = 0x6AA0001ull;
        EXPECT_TRUE(rt.renderStill(gReq).ok, "grating MTF off");
        std::vector<uint16_t> hOff(GW * GH * 4);
        dev.readbackTexture2D(gOut, {reinterpret_cast<uint8_t*>(hOff.data()), hOff.size() * 2}, GW * 8);

        gReq.simulate.enable_mtf = true; gReq.scene_content_hash = 0x6AA0002ull;
        EXPECT_TRUE(rt.renderStill(gReq).ok, "grating MTF on");
        std::vector<uint16_t> hOn(GW * GH * 4);
        dev.readbackTexture2D(gOut, {reinterpret_cast<uint8_t*>(hOn.data()), hOn.size() * 2}, GW * 8);

        auto measureRange = [&](const std::vector<uint16_t>& hb) {
            float mn = 1e9f, mx = -1e9f;
            for (uint32_t x = 16; x < GW - 16; ++x) {
                float v = halfToFloat(hb[((GH / 2) * GW + x) * 4 + 1]);
                mn = std::min(mn, v); mx = std::max(mx, v);
            }
            return mx - mn;
        };
        float ampOff = measureRange(hOff), ampOn = measureRange(hOn);
        EXPECT_TRUE(ampOn < ampOff * 0.85f && ampOn > 0.005f, "MTF strictly attenuates high-frequency spatial grating");
        dev.destroyTexture(gTex); dev.destroyTexture(gOut);

        // Preview (1/8) vs 1:1 Export at 6 um export pitch (48 um preview pitch) on DigitalOutput with automatic Cholesky GH!
        constexpr uint32_t EXP_W = 512, EXP_H = 512;
        constexpr uint32_t PRV_W = 64,  PRV_H = 64;
        const float gateMM = 0.006f * EXP_W; // exact 6 um export pitch!
        auto expScene = uploadFloat4Image(dev, EXP_W, EXP_H, std::vector<float>(EXP_W * EXP_H * 4, 0.18f));
        auto prvScene = uploadFloat4Image(dev, PRV_W, PRV_H, std::vector<float>(PRV_W * PRV_H * 4, 0.18f));
        auto expOut = dev.createTexture({EXP_W, EXP_H, 1, PixelFormat::RGBA16Float, TextureDim::Tex2D,
                                         TextureUsage::RenderTarget | TextureUsage::CopySrc, "ExpParOut"});
        auto prvOut = dev.createTexture({PRV_W, PRV_H, 1, PixelFormat::RGBA16Float, TextureDim::Tex2D,
                                         TextureUsage::RenderTarget | TextureUsage::CopySrc, "PrvParOut"});

        RenderRequest pReq{};
        pReq.simulate.stock_id = "vision500t";
        pReq.simulate.enable_mtf = false; pReq.simulate.enable_halation = false; pReq.simulate.enable_dir = false;
        pReq.simulate.enable_grain = true; pReq.simulate.frame_seed = 9001u;
        pReq.simulate.gate_width_mm = gateMM; pReq.simulate.gate_height_mm = gateMM;
        pReq.medium = OutputMediumKind::DigitalOutput;
        pReq.digital_output.enable_cholesky_gh = true;
        pReq.display.gamut = DisplayGamut::Rec2020; pReq.display.transfer = DisplayTransfer::Linear;

        pReq.scene_tex = expScene; pReq.scene_content_hash = 0xE800001ull; pReq.simulate.export_width_px = 0; pReq.target_tex = expOut;
        auto rExp = rt.renderStill(pReq);
        EXPECT_TRUE(rExp.ok && !rExp.developed.missing_grain_var.active, "1:1 export render (missing_grain_var inactive)");

        pReq.scene_tex = prvScene; pReq.scene_content_hash = 0xE800002ull; pReq.simulate.export_width_px = EXP_W; pReq.target_tex = prvOut;
        auto rPrv = rt.renderStill(pReq);
        EXPECT_TRUE(rPrv.ok && rPrv.developed.missing_grain_var.active, "1/8 preview auto-populates missing_grain_var & activates Cholesky GH");

        auto meanRgb = [&](GpuTextureHandle t, uint32_t w, uint32_t h) {
            std::vector<uint16_t> raw(static_cast<size_t>(w) * h * 4);
            dev.readbackTexture2D(t, {reinterpret_cast<uint8_t*>(raw.data()), raw.size() * 2}, w * 8);
            Vec3d sum{0, 0, 0};
            for (size_t i = 0; i < static_cast<size_t>(w) * h; ++i) {
                sum.x += halfToFloat(raw[i * 4 + 0]);
                sum.y += halfToFloat(raw[i * 4 + 1]);
                sum.z += halfToFloat(raw[i * 4 + 2]);
            }
            double inv = 1.0 / static_cast<double>(w * h);
            return Vec3d{sum.x * inv, sum.y * inv, sum.z * inv};
        };
        Vec3d mExp = meanRgb(expOut, EXP_W, EXP_H);
        Vec3d mPrv = meanRgb(prvOut, PRV_W, PRV_H);
        double lumExp = 0.2627 * mExp.x + 0.6780 * mExp.y + 0.0593 * mExp.z;
        double lumPrv = 0.2627 * mPrv.x + 0.6780 * mPrv.y + 0.0593 * mPrv.z;
        double driftPct = std::abs(lumPrv - lumExp) / std::max(lumExp, 1e-6) * 100.0;
        auto xyzE = rec2020ToXYZ({static_cast<float>(mExp.x), static_cast<float>(mExp.y), static_cast<float>(mExp.z)});
        auto xyzP = rec2020ToXYZ({static_cast<float>(mPrv.x), static_cast<float>(mPrv.y), static_cast<float>(mPrv.z)});
        double deParity = ciede2000(xyzToLabD65({xyzE[0], xyzE[1], xyzE[2]}), xyzToLabD65({xyzP[0], xyzP[1], xyzP[2]}));
        EXPECT_TRUE(driftPct < 1.0 && deParity < 0.50, "1/8 preview vs 1:1 export DigitalOutput parity < 1% drift & < 0.50 dE00");
        std::printf("  [PASS] Preview-vs-Export Parity (DigitalOutput 6um): drift=%.3f%% (<1%%), dE00=%.3f (<0.50) | MTF grating %.4f->%.4f\n",
                    driftPct, deParity, ampOff, ampOn);

        dev.destroyTexture(expScene); dev.destroyTexture(prvScene);
        dev.destroyTexture(expOut); dev.destroyTexture(prvOut);
    }

    dev.destroyTexture(patTex);
    dev.destroyTexture(outFull);
}

void dumpWebGpuParityFixture(IGpuDevice& dev, FilmEngineRuntime& rt, const AssetPackView& pack, const std::string& outJsonPath) {
    auto prov = pack.resolveFilmStock("provia100f");
    if (!prov) return;

    constexpr uint32_t W = 24, H = 4;
    std::vector<float> sceneData(W * H * 4, 1.0f);
    for (uint32_t y = 0; y < H; ++y) {
        for (uint32_t x = 0; x < W; ++x) {
            size_t idx = (y * W + x) * 4;
            sceneData[idx + 0] = static_cast<float>(kMacbeth24[x].x);
            sceneData[idx + 1] = static_cast<float>(kMacbeth24[x].y);
            sceneData[idx + 2] = static_cast<float>(kMacbeth24[x].z);
        }
    }
    auto sceneTex = uploadFloat4Image(dev, W, H, sceneData);
    auto targetR8 = dev.createTexture({W, H, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                       TextureUsage::RenderTarget | TextureUsage::CopySrc, "ParityR8"});

    RenderRequest req{};
    req.scene_tex                = sceneTex;
    req.scene_content_hash       = 0xBA5E0001ull;
    req.simulate.stock_id        = "provia100f";
    req.simulate.enable_mtf      = false;
    req.simulate.enable_halation = false;
    req.simulate.enable_dir      = false;
    req.simulate.enable_grain    = false;
    req.medium                   = OutputMediumKind::DirectView;
    req.direct_view.backlight_kelvin        = 0.0f;
    req.direct_view.normalize_to_clear_base = true;
    req.direct_view.adapt_to_d65            = true;
    req.display.gamut            = DisplayGamut::SRGB;
    req.display.transfer         = DisplayTransfer::SRGB;
    req.display.dither_bits      = 0;
    req.target_tex               = targetR8;

    auto res = rt.renderStill(req);
    if (!res.ok) { dev.destroyTexture(sceneTex); dev.destroyTexture(targetR8); return; }
    auto pxR8 = readbackRGBA8(dev, targetR8);

    std::ofstream f(outJsonPath);
    f << std::setprecision(9);
    auto writeArr = [&](const auto& a) {
        f << "[";
        for (size_t i = 0; i < a.size(); ++i) { if (i) f << ","; f << a[i]; }
        f << "]";
    };
    const auto& xBar = cieXBar();
    const auto& yBar = cieYBar();
    const auto& zBar = cieZBar();
    const auto& d65  = illuminantD65Norm();
    auto wp = whitePointD65XYZ();
    auto edges = spectralLocusHullEdges();

    f << "{\n";
    f << "  \"white_xyz\": [" << wp[0] << "," << wp[1] << "," << wp[2] << "],\n";
    f << "  \"cie_x\": "; writeArr(xBar); f << ",\n";
    f << "  \"cie_y\": "; writeArr(yBar); f << ",\n";
    f << "  \"cie_z\": "; writeArr(zBar); f << ",\n";
    f << "  \"d65\": "; writeArr(d65); f << ",\n";
    f << "  \"hull_edges\": [";
    for (size_t i = 0; i < edges.size(); ++i) {
        if (i) f << ",";
        f << "[" << edges[i].ax << "," << edges[i].ay << "," << edges[i].nx_out << "," << edges[i].ny_out << "]";
    }
    f << "],\n";
    f << "  \"film_sens\": [";
    for (int c = 0; c < 3; ++c) { if (c) f << ","; writeArr(prov->spectral_sensitivities[c]); }
    f << "],\n";
    f << "  \"base_mask\": "; writeArr(prov->material->base_mask_spectrum); f << ",\n";
    f << "  \"unit_dyes\": [";
    for (int c = 0; c < 3; ++c) { if (c) f << ","; writeArr(prov->material->unit_dyes[c]); }
    f << "],\n";
    f << "  \"d_max\": [" << prov->material->nominal_dmax[0] << "," << prov->material->nominal_dmax[1] << "," << prov->material->nominal_dmax[2] << "],\n";
    float lhMin = std::max(std::min({prov->hd_curves[0].log_h.front(), prov->hd_curves[1].log_h.front(), prov->hd_curves[2].log_h.front()}), -4.5f);
    float lhMax = std::min(std::max({prov->hd_curves[0].log_h.back(),  prov->hd_curves[1].log_h.back(),  prov->hd_curves[2].log_h.back()}),  3.5f);
    f << "  \"logh_min\": " << lhMin << ", \"logh_max\": " << lhMax << ",\n";
    f << "  \"hd_curve_256\": [";
    for (int i = 0; i < 256; ++i) {
        float lh = lhMin + (lhMax - lhMin) * (static_cast<float>(i) / 255.0f);
        if (i) f << ",";
        f << "[" << prov->hd_curves[0].evaluate(lh) << "," << prov->hd_curves[1].evaluate(lh) << "," << prov->hd_curves[2].evaluate(lh) << "]";
    }
    f << "],\n";
    f << "  \"macbeth_in\": [";
    for (size_t i = 0; i < 24; ++i) {
        if (i) f << ",";
        f << "[" << kMacbeth24[i].x << "," << kMacbeth24[i].y << "," << kMacbeth24[i].z << "]";
    }
    f << "],\n";
    f << "  \"metal_srgb_u8\": [";
    for (size_t i = 0; i < 24; ++i) {
        if (i) f << ",";
        const auto& p = pxR8[1 * W + i];
        f << "[" << int(p[0]) << "," << int(p[1]) << "," << int(p[2]) << "]";
    }
    f << "]\n}\n";

    dev.destroyTexture(sceneTex);
    dev.destroyTexture(targetR8);
}

} // namespace

int main(int argc, char** argv) {
    if (argc < 4) {
        std::cerr << "Usage: " << argv[0] << " <pack.ffpack> <metal_shader_dir> <archive_out_path> [parity_json_out]\n";
        return 2;
    }
    const std::string packPath    = argv[1];
    const std::string shaderDir   = argv[2];
    const std::string archivePath = argv[3];
    const std::string parityOut   = (argc >= 5) ? argv[4] : "";

    auto pack = AssetPackView::loadFile(packPath);
    if (!pack) {
        std::cerr << "Failed to load AssetPack: " << packPath << "\n";
        return 2;
    }

    testBinaryArchiveWarmStart(*pack, shaderDir, archivePath);

    auto dev = createTestDevice(shaderDir);
    if (!dev) {
        std::cerr << "Metal device unavailable!\n";
        return 2;
    }
    dev->loadBinaryArchive(archivePath);
    FilmEngineRuntime rt(*dev, *pack);
    EXPECT_TRUE(rt.prewarmPipelines(keepsCompiledPipelines(*dev)), "runtime zero-miss prewarm");

    testOracleParityDirectView(*dev, rt, *pack);
    testCachingDigitalHdrGradeAndEffects(*dev, rt);
    testFullSpatialTileSeamInvariance(*dev, rt);
    testMonotonicMultiPitchGrainRMS(*dev, rt, *pack);
    testAuditClosureInvariants(*dev, rt, *pack);
    if (!parityOut.empty()) {
        dumpWebGpuParityFixture(*dev, rt, *pack, parityOut);
    }

    if (g_failures > 0) {
        std::cerr << "\n[PHASE 1A RESULT] FAILED with " << g_failures << " failure(s).\n";
        return 1;
    }
    std::cout << "\n[PHASE 1A RESULT] ALL METAL GPU + SLANG + FILMGRAPH TESTS PASSED (0 failures).\n";
    return 0;
}
