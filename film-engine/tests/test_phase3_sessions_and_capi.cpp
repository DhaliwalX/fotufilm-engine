#include "test_gpu.hpp"

#include "film/assets/pack_loader.hpp"
#include "film/capi/film_capi.h"
#include "film/compute/backend.hpp"
#include "film/finishing/film_finishing.hpp"
#include "film/graph/gpu_params.hpp"
#include "film/lens/film_lens.hpp"
#include "film/oracle/film_test_oracle.hpp"
#include "film/scanner/film_scanner.hpp"
#include "film/session/sessions.hpp"
#include "golden_shipping_fotufilm.hpp"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <iostream>
#include <string>
#include <vector>

extern "C" int run_pure_c99_capi_test(const char* ffpack_path, const char* shader_dir);

namespace {

using namespace film::core;
using namespace film::assets;
using namespace film::compute;
using namespace film::graph;
using namespace film::print;
using namespace film::scanner;
using namespace film::lens;
using namespace film::finishing;
using namespace film::session;
using namespace film::oracle;
using namespace film::tests::goldens;

int g_failures = 0;

#define EXPECT_TRUE(cond, msg)                                                           \
    do {                                                                                 \
        if (!(cond)) {                                                                   \
            std::cerr << "[FAIL] " << __FILE__ << ":" << __LINE__ << " (" << (msg)       \
                      << "): condition `" #cond "` failed\n";                            \
            ++g_failures;                                                                \
        }                                                                                \
    } while (0)

#define EXPECT_NEAR(a, b, tol, msg)                                                      \
    do {                                                                                 \
        double _va = static_cast<double>(a);                                             \
        double _vb = static_cast<double>(b);                                             \
        double _err = std::abs(_va - _vb);                                               \
        if (!(_err <= (tol))) {                                                          \
            std::cerr << "[FAIL] " << __FILE__ << ":" << __LINE__ << " (" << (msg)       \
                      << "): |" << _va << " - " << _vb << "| = " << _err                 \
                      << " > tol " << (tol) << "\n";                                     \
            ++g_failures;                                                                \
        }                                                                                \
    } while (0)

GpuTextureHandle uploadUniformRGBA32F(IGpuDevice& dev, uint32_t w, uint32_t h, float r, float g, float b, const char* lbl) {
    std::vector<float> pix(static_cast<size_t>(w) * h * 4);
    for (size_t i = 0; i < static_cast<size_t>(w) * h; ++i) {
        pix[i * 4 + 0] = r;
        pix[i * 4 + 1] = g;
        pix[i * 4 + 2] = b;
        pix[i * 4 + 3] = 1.0f;
    }
    auto tex = dev.createTexture({w, h, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                  TextureUsage::Sampled | TextureUsage::CopyDst, lbl});
    dev.uploadTexture2D(tex, {reinterpret_cast<const uint8_t*>(pix.data()), pix.size() * sizeof(float)}, w * 16);
    return tex;
}

std::vector<uint8_t> readbackRGBA8(IGpuDevice& dev, GpuTextureHandle tex, uint32_t w, uint32_t h) {
    std::vector<uint8_t> out(static_cast<size_t>(w) * h * 4);
    dev.readbackTexture2D(tex, out, w * 4);
    return out;
}

std::vector<float> readbackRGBA32F(IGpuDevice& dev, GpuTextureHandle tex, uint32_t w, uint32_t h) {
    std::vector<float> out(static_cast<size_t>(w) * h * 4);
    dev.readbackTexture2D(tex, {reinterpret_cast<uint8_t*>(out.data()), out.size() * sizeof(float)}, w * 16);
    return out;
}

void testFilmLensPreGate(RenderContext& ctx) {
    std::cout << "--- Test 1: FilmLens Pre-Gate (Wratten 85B/80A/25A, Pro-Mist Bloom, cos^4 Vignette, Glare) ---\n";
    auto& dev = ctx.device();

    // 1A. Spectral Wratten gain invariants
    float ff85b = 0.0f, ff80a = 0.0f, ff25 = 0.0f;
    auto g85b = computeRec2020FilterGains(wrattenFilterTransmittance(WrattenFilterPreset::Wratten85B), false, &ff85b);
    auto g80a = computeRec2020FilterGains(wrattenFilterTransmittance(WrattenFilterPreset::Wratten80A), false, &ff80a);
    auto g25  = computeRec2020FilterGains(wrattenFilterTransmittance(WrattenFilterPreset::Wratten25Red), false, &ff25);

    EXPECT_TRUE(g85b[0] > g85b[1] && g85b[1] > g85b[2], "Wratten 85B warms (R > G > B)");
    EXPECT_TRUE(ff85b > 0.50f && ff85b < 0.90f, "Wratten 85B physical filter factor ~2/3 stop");
    EXPECT_TRUE(g80a[2] > g80a[1] && g80a[1] > g80a[0], "Wratten 80A cools (B > G > R)");
    EXPECT_TRUE(ff80a > 1.75f && ff80a < 2.25f, "Wratten 80A physical filter factor ~2.0 stops");
    EXPECT_TRUE(g25[0] > 0.70f && g25[1] < 0.02f && g25[2] < 0.01f, "Wratten 25A Red blocks green & blue strongly");

    // 1A-ii. Bloom with threshold > 0 is strictly energy-bounded (uniform 2.0 field invariant!) + 25A veiling glare has zero G/B bleed!
    {
        auto uni2 = uploadUniformRGBA32F(dev, 32, 32, 2.0f, 2.0f, 2.0f, "LensUni2");
        auto uniOut = dev.createTexture({32, 32, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                         TextureUsage::Sampled | TextureUsage::Storage | TextureUsage::CopySrc, "LensUniOut"});
        FilmLensConfig lc{};
        lc.bloom_strength  = 0.5f;
        lc.bloom_sigma_px  = 4.0f;
        lc.bloom_threshold = 0.5f;
        EXPECT_TRUE(ctx.lensPipeline().apply(uni2, lc, uniOut), "Lens bloom threshold>0 on uniform 2.0");
        auto px = readbackRGBA32F(dev, uniOut, 32, 32);
        EXPECT_NEAR(px[(16 * 32 + 16) * 4 + 1], 2.0, 1e-4, "Bloom with threshold>0 adds ZERO net energy on uniform 2.0 field");

        FilmLensConfig r25{};
        r25.filter_preset = WrattenFilterPreset::Wratten25Red;
        r25.veiling_glare = 0.05f;
        EXPECT_TRUE(ctx.lensPipeline().apply(uni2, r25, uniOut), "Lens 25A + veiling glare");
        auto px25 = readbackRGBA32F(dev, uniOut, 32, 32);
        EXPECT_TRUE(px25[(16 * 32 + 16) * 4 + 2] < 0.005f, "Veiling glare behind Wratten 25 Red has zero blue bleed");
        EXPECT_TRUE(!ctx.lensPipeline().apply(uni2, lc, uni2), "FilmLens rejects in == out aliasing");
        dev.destroyTexture(uni2);
        dev.destroyTexture(uniOut);
    }

    // 1B. GPU bloom + cos^4 vignette + veiling glare + Wratten 25A on synthetic highlight spot + dark background
    constexpr uint32_t W = 64, H = 64;
    std::vector<float> scene(W * H * 4, 0.0f);
    for (uint32_t y = 0; y < H; ++y) {
        for (uint32_t x = 0; x < W; ++x) {
            size_t o = (static_cast<size_t>(y) * W + x) * 4;
            bool hotSpot = (x >= 30 && x <= 34 && y >= 30 && y <= 34);
            scene[o + 0] = hotSpot ? 12.0f : 0.18f;
            scene[o + 1] = hotSpot ? 12.0f : 0.18f;
            scene[o + 2] = hotSpot ? 12.0f : 0.18f;
            scene[o + 3] = 1.0f;
        }
    }
    auto inTex = dev.createTexture({W, H, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                    TextureUsage::Sampled | TextureUsage::CopyDst, "LensIn"});
    dev.uploadTexture2D(inTex, {reinterpret_cast<const uint8_t*>(scene.data()), scene.size() * sizeof(float)}, W * 16);
    auto outTex = dev.createTexture({W, H, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                     TextureUsage::Sampled | TextureUsage::Storage | TextureUsage::CopySrc, "LensOut"});

    FilmLensConfig cfg{};
    cfg.filter_preset       = WrattenFilterPreset::Wratten85B;
    cfg.bloom_strength      = 0.25f;
    cfg.bloom_sigma_px      = 4.0f;
    cfg.bloom_threshold     = 0.0f; // Pure energy-conserving Pro-Mist optical PSF scatter
    cfg.veiling_glare       = 0.02f;
    cfg.vignette_cos4_power = 1.2f;

    double gpuMs = 0.0;
    EXPECT_TRUE(ctx.lensPipeline().apply(inTex, cfg, outTex, &gpuMs), "FilmLensPipeline::apply succeeded");
    auto res = readbackRGBA32F(dev, outTex, W, H);

    // Adjacent pixel (37, 32) outside hotSpot must be lifted by bloom above plain 0.18*g85b + glare
    auto pxAt = [&](uint32_t x, uint32_t y) {
        size_t o = (static_cast<size_t>(y) * W + x) * 4;
        return std::array<float, 3>{res[o + 0], res[o + 1], res[o + 2]};
    };
    auto nearSpot = pxAt(37, 32);
    auto farMid   = pxAt(16, 32);
    auto corner   = pxAt(0, 0);

    EXPECT_TRUE(nearSpot[0] > farMid[0] * 1.4f, "Pro-Mist optical bloom spills linear radiance around highlight");
    EXPECT_TRUE(corner[0] < farMid[0] * 0.75f, "Natural cos^4 optical vignette darkens corners smoothly");
    EXPECT_TRUE(farMid[0] > farMid[2] * 1.5f, "Wratten 85B pre-gate filter warms scene radiance (R > B)");

    dev.destroyTexture(inTex);
    dev.destroyTexture(outTex);
    std::cout << "  [PASS] Wratten 85B (ff=" << ff85b << " stops), 80A, 25A Red, bloom ("
              << nearSpot[0] << " vs " << farMid[0] << "), cos^4 corner (" << corner[0] << ") verified\n";
}

void testFilmFinishing(RenderContext& ctx) {
    std::cout << "--- Test 2: FilmFinishing (Glossy vs Lustre vs MatteRag + Darkroom Easel Border) ---\n";
    auto& dev = ctx.device();
    constexpr uint32_t W = 64, H = 64;

    // Input pure black image so surface matte lift and warm fiber border are cleanly measurable
    std::vector<uint8_t> black(W * H * 4, 0u);
    for (size_t i = 0; i < W * H; ++i) black[i * 4 + 3] = 255u;
    auto inTex = dev.createTexture({W, H, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                    TextureUsage::Sampled | TextureUsage::CopyDst, "FinishIn"});
    dev.uploadTexture2D(inTex, black, W * 4);
    auto outTex = dev.createTexture({W, H, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                     TextureUsage::RenderTarget | TextureUsage::CopySrc, "FinishOut"});

    FilmFinishingConfig fGlossy{};
    fGlossy.surface = PaperSurfaceFinish::Glossy;
    EXPECT_TRUE(ctx.finishingPipeline().apply(inTex, fGlossy, outTex), "Glossy finish pass");
    auto pGlossy = readbackRGBA8(dev, outTex, W, H);

    FilmFinishingConfig fMatte{};
    fMatte.surface         = PaperSurfaceFinish::MatteRag;
    fMatte.border_fraction = 0.125f; // 8 px warm white easel border
    fMatte.border_color    = {0.96f, 0.95f, 0.92f};
    EXPECT_TRUE(ctx.finishingPipeline().apply(inTex, fMatte, outTex), "MatteRag + border finish pass");
    auto pMatte = readbackRGBA8(dev, outTex, W, H);

    size_t cIdx = (32u * W + 32u) * 4;
    EXPECT_TRUE(pGlossy[cIdx] == 0, "Glossy preserves true 0 black floor");
    EXPECT_TRUE(pMatte[cIdx] >= 6 && pMatte[cIdx] <= 14, "MatteRag lifts diffuse black floor (~0.035)");
    EXPECT_TRUE(pMatte[0] >= 240 && pMatte[1] >= 238 && pMatte[2] >= 230, "Outer pixel renders warm fiber easel border");

    dev.destroyTexture(inTex);
    dev.destroyTexture(outTex);
    std::cout << "  [PASS] Glossy black=" << int(pGlossy[cIdx]) << " vs MatteRag black=" << int(pMatte[cIdx])
              << " | Easel border RGB=(" << int(pMatte[0]) << "," << int(pMatte[1]) << "," << int(pMatte[2]) << ")\n";
}

void testStillSessionProxyInvariance(RenderContext& ctx) {
    std::cout << "--- Test 3: StillSession Canonical Proxy FilmStats Invariance (Full vs Bright-Only Zoomed ROI) ---\n";
    auto& dev = ctx.device();
    auto v500 = ctx.pack().resolveFilmStock("vision500t");
    EXPECT_TRUE(v500 && v500->material, "resolve vision500t");
    if (!v500 || !v500->material) return;

    // Build a synthetic physical negative scan where top-left quadrant is dense highlight (+2 EV)
    // and the remaining 75% of the frame is dark (-1.5 EV).
    // Without a canonical full-frame proxy, zooming into the top-left ROI would swing auto-exposure by > 2 EV!
    constexpr uint32_t W = 128, H = 128;
    const auto lamp = scannerBacklightSpectrum(ScannerBacklightKind::WhiteLED);
    const auto sens = scannerSensorSensitivities(ScannerSensorKind::GenericBayerCMOS);

    auto devDark   = simulateFilmPoint({0.06, 0.06, 0.06}, *v500, 0.0, true, 0.0);
    auto devBright = simulateFilmPoint({0.75, 0.75, 0.75}, *v500, 0.0, true, 0.0);
    auto scDark    = virtualScanFilmPoint(*v500->material, devDark.net_d,   lamp, sens, 0.0, {0, 0, 0});
    auto scBright  = virtualScanFilmPoint(*v500->material, devBright.net_d, lamp, sens, 0.0, {0, 0, 0});

    std::vector<float> scanPix(W * H * 4, 1.0f);
    for (uint32_t y = 0; y < H; ++y) {
        for (uint32_t x = 0; x < W; ++x) {
            bool brightQuad = (x < W / 2 && y < H / 2);
            const auto& rgb = brightQuad ? scBright.linear_rgb : scDark.linear_rgb;
            size_t o = (static_cast<size_t>(y) * W + x) * 4;
            scanPix[o + 0] = rgb[0];
            scanPix[o + 1] = rgb[1];
            scanPix[o + 2] = rgb[2];
        }
    }
    auto scanTex = dev.createTexture({W, H, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                      TextureUsage::Sampled | TextureUsage::CopyDst, "StillScanIn"});
    dev.uploadTexture2D(scanTex, {reinterpret_cast<const uint8_t*>(scanPix.data()), scanPix.size() * sizeof(float)}, W * 16);

    auto fullOut = dev.createTexture({W, H, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                      TextureUsage::RenderTarget | TextureUsage::CopySrc, "StillFullOut"});
    auto roiOut  = dev.createTexture({W / 2, H / 2, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                      TextureUsage::RenderTarget | TextureUsage::CopySrc, "StillRoiOut"});

    UnifiedGraphConfig g{};
    g.producer                = ProducerKind::Scan;
    g.scanner.tier            = ScannerCalibrationTier::Tier2_GuidedSetup;
    g.scanner.target_stock_id = "vision500t";
    g.scanner.backlight_kind  = ScannerBacklightKind::WhiteLED;
    g.scanner.sensor_kind     = ScannerSensorKind::GenericBayerCMOS;
    g.scanner.anchor_mode     = BaseAnchorMode::FilmBorderRebate;
    g.scanner.clear_base_rgb  = scDark.clear_rebate_rgb;
    g.medium                  = SessionMediumKind::TransmissionPrint;
    g.transmission_print.print_id = "vision2383";
    g.auto_expose             = true;

    StillSession still(ctx, 1024);
    auto rFull = still.render(scanTex, 0xA11CE001ull, g, fullOut);
    EXPECT_TRUE(rFull.ok && !rFull.proxy_cache_hit, "StillSession full render builds canonical proxy");
    EXPECT_TRUE(std::abs(rFull.solved_exposure_ev) > 0.25f, "Uncalibrated scan auto-exposes dark majority scene");

    // Now render zoomed ROI over ONLY the bright quadrant (0, 0, 64, 64)
    auto rRoi = still.render(scanTex, 0xA11CE001ull, g, roiOut, {0, 0, W / 2, H / 2});
    EXPECT_TRUE(rRoi.ok && rRoi.proxy_cache_hit, "Zoomed ROI hits canonical full-frame proxy cache");
    EXPECT_NEAR(rRoi.solved_exposure_ev, rFull.solved_exposure_ev, 1e-6,
                "EXACT 0.000000 EV solver invariance between full frame and bright-only zoomed ROI!");

    // Re-render full frame with tweaked printer lights -> BOTH proxy AND developed caches HIT!
    g.transmission_print.printer_lights_rgb = {28.0f, 25.0f, 23.0f};
    auto rTweak = still.render(scanTex, 0xA11CE001ull, g, fullOut);
    EXPECT_TRUE(rTweak.ok && rTweak.proxy_cache_hit, "Downstream printer-light tweak hits canonical proxy cache");

    dev.destroyTexture(scanTex);
    dev.destroyTexture(fullOut);
    dev.destroyTexture(roiOut);
    std::cout << "  [PASS] Full vs Bright-Only ROI solved_ev=" << rFull.solved_exposure_ev
              << " vs " << rRoi.solved_exposure_ev << " EV (0.000000 drift, proxy_hit=" << rRoi.proxy_cache_hit << ")\n";
}

void testRollSessionConsistency(RenderContext& ctx) {
    std::cout << "--- Test 4: RollSession Pass-1 Cross-Frame Calibration & Pass-2 Roll-Consistent Printing ---\n";
    auto& dev = ctx.device();
    auto v500 = ctx.pack().resolveFilmStock("vision500t");
    if (!v500 || !v500->material) return;

    const auto lamp = scannerBacklightSpectrum(ScannerBacklightKind::WhiteLED);
    const auto sens = scannerSensorSensitivities(ScannerSensorKind::GenericBayerCMOS);

    // 5-frame scanned roll: 1 dark (-2 EV), 3 normal (0 EV), 1 bright (+2 EV)
    const std::array<float, 5> frameY = {0.045f, 0.18f, 0.18f, 0.18f, 0.72f};
    constexpr uint32_t W = 32, H = 32;
    std::vector<RollFrameInput> rollFrames;
    std::vector<GpuTextureHandle> textures;

    for (size_t i = 0; i < frameY.size(); ++i) {
        auto devF = simulateFilmPoint({frameY[i], frameY[i], frameY[i]}, *v500, 0.0, true, 0.0);
        auto scF  = virtualScanFilmPoint(*v500->material, devF.net_d, lamp, sens, 0.0, {0, 0, 0});
        auto tex  = uploadUniformRGBA32F(dev, W, H, scF.linear_rgb[0], scF.linear_rgb[1], scF.linear_rgb[2], "RollFrame");
        textures.push_back(tex);
        RollFrameInput rfi{};
        rfi.input_tex         = tex;
        rfi.content_hash      = 0x70110000ull + i;
        rfi.has_border_sample = true;
        // Inject one noisy outlier border on frame 0 to verify robust median rejection!
        float jitter = (i == 0) ? 1.15f : 1.0f;
        rfi.border_rgb = {scF.clear_rebate_rgb[0] * jitter, scF.clear_rebate_rgb[1] * jitter, scF.clear_rebate_rgb[2] * jitter};
        rollFrames.push_back(rfi);
    }

    UnifiedGraphConfig baseG{};
    baseG.producer                = ProducerKind::Scan;
    baseG.scanner.tier            = ScannerCalibrationTier::Tier2_GuidedSetup;
    baseG.scanner.target_stock_id = "vision500t";
    baseG.scanner.backlight_kind  = ScannerBacklightKind::WhiteLED;
    baseG.scanner.sensor_kind     = ScannerSensorKind::GenericBayerCMOS;
    baseG.scanner.anchor_mode     = BaseAnchorMode::FilmBorderRebate;
    baseG.medium                  = SessionMediumKind::TransmissionPrint;
    baseG.transmission_print.print_id = "vision2383";

    RollSession roll(ctx);
    auto cal = roll.analyzeRoll(rollFrames, baseG);
    EXPECT_TRUE(cal.valid && cal.frame_count == 5, "RollSession Pass-1 analyzed all 5 frames");
    // Median border must reject the 1.15x outlier on frame 0 and match the clean rebate!
    EXPECT_NEAR(cal.median_border_rgb[1], rollFrames[2].border_rgb[1], 1e-5, "Roll median border rejects outlier");

    // Pass 2: Render dark frame (#0) and bright frame (#4) locked to RollCalibration
    auto outDark   = dev.createTexture({W, H, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                        TextureUsage::RenderTarget | TextureUsage::CopySrc, "RollDarkOut"});
    auto outBright = dev.createTexture({W, H, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                        TextureUsage::RenderTarget | TextureUsage::CopySrc, "RollBrightOut"});
    auto rDark   = roll.renderFrame(rollFrames[0], baseG, outDark);
    auto rBright = roll.renderFrame(rollFrames[4], baseG, outBright);
    EXPECT_TRUE(rDark.ok && rBright.ok, "RollSession Pass-2 rendered dark and bright frames");

    auto pDark   = readbackRGBA8(dev, outDark, W, H);
    auto pBright = readbackRGBA8(dev, outBright, W, H);
    size_t mid = ((H / 2) * W + (W / 2)) * 4;
    EXPECT_TRUE(pBright[mid + 1] > pDark[mid + 1] + 80,
                "Roll-consistent print preserves true relative exposure (bright >> dark, no per-frame pumping!)");

    // Verify ReflectionPaperVC with empty vc_passes synthesizes default pass with roll_exposure_ev on B&W mono film!
    {
        auto hp5Scene = uploadUniformRGBA32F(dev, W, H, 0.18f, 0.18f, 0.18f, "RollVcMono");
        RollFrameInput monoFrame{};
        monoFrame.input_tex = hp5Scene;
        monoFrame.content_hash = 0x7011BB01ull;
        UnifiedGraphConfig vcG{};
        vcG.producer = ProducerKind::Simulate;
        vcG.simulate.stock_id = "hp5plus400";
        vcG.simulate.enable_grain = false;
        vcG.medium = SessionMediumKind::ReflectionPaperVC;
        vcG.paper_vc.paper_id = "vc_bw_multigrade";
        vcG.vc_passes.clear();
        RollSession monoRoll(ctx);
        auto mCal = monoRoll.analyzeRoll({&monoFrame, 1}, vcG);
        auto rVc = monoRoll.renderFrame(monoFrame, vcG, outBright);
        EXPECT_TRUE(mCal.valid && rVc.ok, "RollSession PaperVC with empty vc_passes renders cleanly using roll_exposure_ev");
        dev.destroyTexture(hp5Scene);
    }

    dev.destroyTexture(outDark);
    dev.destroyTexture(outBright);
    for (auto t : textures) dev.destroyTexture(t);
    std::cout << "  [PASS] 5-frame roll analyzed (roll_ev=" << cal.roll_exposure_ev
              << " EV) | Dark G=" << int(pDark[mid + 1]) << " vs Bright G=" << int(pBright[mid + 1]) << "/255\n";
}

void testStreamSessionZeroAllocSoak120(RenderContext& ctx) {
    std::cout << "--- Test 5: StreamSession 120-Frame Zero-Alloc Soak Test + Temporal EMA + Monotonic Seed ---\n";
    auto& dev = ctx.device();
    constexpr uint32_t W = 256, H = 144;

    auto sceneMid    = uploadUniformRGBA32F(dev, W, H, 0.18f, 0.18f, 0.18f, "StreamMid");
    auto sceneBright = uploadUniformRGBA32F(dev, W, H, 0.45f, 0.45f, 0.45f, "StreamBright");
    auto target      = dev.createTexture({W, H, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                          TextureUsage::RenderTarget | TextureUsage::CopySrc, "StreamTarget"});

    StreamConfig cfg{};
    cfg.simulate.stock_id        = "vision500t";
    cfg.simulate.enable_mtf      = true;
    cfg.simulate.enable_halation = true;
    cfg.simulate.enable_dir      = true;
    cfg.simulate.enable_grain    = true;
    cfg.medium                   = SessionMediumKind::TransmissionPrint;
    cfg.transmission_print.print_id = "vision2383";
    cfg.ring_depth               = 3u;
    cfg.base_frame_seed          = 5000u;
    cfg.enable_temporal_stats    = true;
    cfg.ema_alpha                = 0.20f;
    cfg.apply_ema_auto_exposure  = true;

    StreamSession stream(ctx);
    EXPECT_TRUE(stream.prepare(W, H, PixelFormat::RGBA8Unorm, cfg), "StreamSession::prepare(256x144, ring=3)");

    // Snapshot GPU memory & transient pool counters AFTER prepare() — MUST stay 100% FLAT across ALL 120 frames!
    dev.resetPeakTextureBytes();
    const uint64_t steadyAllocBytes = dev.allocatedTextureBytes();
    const uint64_t steadyBufBytes   = dev.allocatedBufferBytes();
    const uint64_t steadyPeakBytes  = dev.peakTextureBytes();
    const uint64_t steadyPoolAllocs = ctx.runtime().transientPoolAllocations();

    std::vector<uint8_t> frame0Pix, frame1Pix;
    float emaFrame0 = 0.0f, emaFrame60 = 0.0f, emaFrame119 = 0.0f;
    double totalGpuMs = 0.0;

    for (uint32_t i = 0; i < 120; ++i) {
        // Step-change scene brightness at frame 60 to test temporal EMA convergence!
        GpuTextureHandle inTex = (i < 60) ? sceneMid : sceneBright;
        auto fr = stream.renderFrame(inTex, cfg, target);
        EXPECT_TRUE(fr.ok, "StreamSession::renderFrame ok");
        EXPECT_TRUE(fr.frame_index == i, "monotonic frame_index");
        EXPECT_TRUE(fr.ring_slot == (i % 3u), "ring_slot wraps cleanly 0,1,2");
        EXPECT_TRUE(fr.effective_seed == cfg.base_frame_seed + i, "monotonic deterministic frame_seed");
        totalGpuMs += fr.gpu_ms;

        if (i == 0)  { frame0Pix = readbackRGBA8(dev, target, W, H); emaFrame0 = fr.ema_stats.p50_d[1]; }
        if (i == 1)  { frame1Pix = readbackRGBA8(dev, target, W, H); }
        if (i == 60) { emaFrame60 = fr.ema_stats.p50_d[1]; }
        if (i == 119){ emaFrame119 = fr.ema_stats.p50_d[1]; }
    }

    // ZERO steady-state allocations invariant (textures AND buffers)!
    EXPECT_TRUE(dev.allocatedTextureBytes() == steadyAllocBytes,
                "ZERO steady-state texture byte growth over 120 frames");
    EXPECT_TRUE(dev.allocatedBufferBytes() == steadyBufBytes,
                "ZERO steady-state buffer byte growth over 120 frames");
    EXPECT_TRUE(dev.peakTextureBytes() == steadyPeakBytes,
                "ZERO transient texture/buffer peak spikes over 120 frames");
    EXPECT_TRUE(ctx.runtime().transientPoolAllocations() == steadyPoolAllocs,
                "ZERO TransientTexturePool allocations over 120 frames");

    // Monotonic grain evolution: frame 0 != frame 1, and resetting temporal state reproduces frame 0 bit-exact!
    uint32_t diff01 = 0;
    for (size_t k = 0; k < frame0Pix.size(); ++k) if (frame0Pix[k] != frame1Pix[k]) ++diff01;
    EXPECT_TRUE(diff01 > 1000, "Monotonic frame_seed evolves film grain between frames 0 and 1");

    stream.resetTemporalState();
    auto frReplay0 = stream.renderFrame(sceneMid, cfg, target);
    EXPECT_TRUE(frReplay0.ok && frReplay0.effective_seed == cfg.base_frame_seed, "resetTemporalState re-seeds cleanly");
    auto replayPix0 = readbackRGBA8(dev, target, W, H);
    EXPECT_TRUE(replayPix0 == frame0Pix, "Replaying frame 0 after reset is 100% bit-exact!");

    // Temporal EMA smoothness: frame 60 (first bright frame) moves partway toward bright density; frame 119 converges higher!
    EXPECT_TRUE(emaFrame60 > emaFrame0 + 0.02f && emaFrame119 > emaFrame60 + 0.05f,
                "Temporal EMA smooths step-change density cleanly without jumping instantaneously");

    stream.releaseResources();
    dev.destroyTexture(sceneMid);
    dev.destroyTexture(sceneBright);
    dev.destroyTexture(target);

    std::cout << "  [PASS] 120-frame soak: 0 texture allocs, 0 buffer allocs, 0 pool allocs, peakVRAM="
              << (steadyPeakBytes / (1024.0 * 1024.0)) << " MB (flat!) | avgGPU="
              << (totalGpuMs / 120.0) << " ms | EMA p50G: " << emaFrame0 << " -> " << emaFrame60
              << " -> " << emaFrame119 << " D | Replay0 bit-exact!\n";
}

// A stream wide enough to meter on its quarter-size develop must meter the frame it is rendering
// when the output medium's MTF pass makes the full-size develop unfused.
void testStreamMeterWithMediumMtf(RenderContext& ctx) {
    std::cout << "--- Test: StreamSession statistics on a print medium at metering size ---\n";
    auto& dev = ctx.device();
    auto measure = [&](uint32_t W, uint32_t H, float grey, const char* label) {
        auto scene  = uploadUniformRGBA32F(dev, W, H, grey, grey, grey, label);
        auto target = dev.createTexture({W, H, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                         TextureUsage::RenderTarget | TextureUsage::CopySrc, "MeterMtfTarget"});
        StreamConfig cfg{};
        cfg.simulate.stock_id           = "vision500t";
        cfg.simulate.enable_mtf         = true;
        cfg.simulate.enable_halation    = true;
        cfg.simulate.enable_dir         = true;
        cfg.simulate.enable_grain       = false;
        cfg.medium                      = SessionMediumKind::TransmissionPrint;
        cfg.transmission_print.print_id = "vision2383";
        cfg.ring_depth                  = 3u;
        cfg.enable_temporal_stats       = true;
        cfg.apply_ema_auto_exposure     = false;
        StreamSession stream(ctx);
        EXPECT_TRUE(stream.prepare(W, H, PixelFormat::RGBA8Unorm, cfg), "stream prepares for the metering check");
        float p50 = -1.0f;
        for (uint32_t i = 0; i < 4; ++i) {
            auto fr = stream.renderFrame(scene, cfg, target);
            EXPECT_TRUE(fr.ok, "stream frame renders for the metering check");
            p50 = fr.current_stats.p50_d[1];
        }
        stream.releaseResources();
        dev.destroyTexture(scene);
        dev.destroyTexture(target);
        return p50;
    };
    // 256x144 meters on the full-size develop; 1280x720 meters on the quarter-size one.
    const float smallMid   = measure(256, 144, 0.18f, "MeterMtfSmallMid");
    const float largeMid   = measure(1280, 720, 0.18f, "MeterMtfLargeMid");
    const float largeBright = measure(1280, 720, 0.72f, "MeterMtfLargeBright");
    EXPECT_TRUE(smallMid > 0.05f, "small stream reports a median density for mid grey");
    EXPECT_NEAR(largeMid, smallMid, 0.03f, "metering-size stream reports the same median density as the small one");
    EXPECT_TRUE(largeBright > largeMid + 0.15f, "two stops more light reads as more negative density");
    std::printf("  median green density: 256x144 %.4f, 1280x720 %.4f, 1280x720 at +2 EV %.4f\n",
                smallMid, largeMid, largeBright);
}

// A full-size export asks for the picture a few rows at a time to bound its memory. Those rows have to be the
// whole-frame render's own pixels, grain, glow, edges and metering included.
void testStillRowPassesMatchWholeFrame(RenderContext& ctx) {
    std::cout << "--- Test: StillSession row passes match the whole-frame render ---\n";
    auto& dev = ctx.device();
    constexpr uint32_t W = 1800, H = 1604, kPasses = 3; // Over 2.6 MP, so the whole frame develops in tiles.

    std::vector<float> scene(static_cast<size_t>(W) * H * 4, 1.0f);
    for (uint32_t y = 0; y < H; ++y) {
        for (uint32_t x = 0; x < W; ++x) {
            float* px = &scene[(static_cast<size_t>(y) * W + x) * 4];
            const float ramp  = 0.02f + 0.6f * static_cast<float>(x) / W;
            const float check = (((x / 37) ^ (y / 41)) & 1u) ? 1.6f : 0.7f;
            px[0] = ramp * check;
            px[1] = ramp * (0.5f + 0.7f * static_cast<float>(y) / H);
            px[2] = 0.3f * check * (1.0f - 0.6f * static_cast<float>(x) / W);
            // A light on the first seam, so its halation has to cross it.
            const float dx = static_cast<float>(x) - W / 2.0f, dy = static_cast<float>(y) - H / 3.0f;
            if (dx * dx + dy * dy < 900.0f) px[0] = px[1] = px[2] = 9.0f;
        }
    }
    auto sceneTex = dev.createTexture({W, H, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                       TextureUsage::Sampled | TextureUsage::CopyDst, "RowPassScene"});
    dev.uploadTexture2D(sceneTex, {reinterpret_cast<const uint8_t*>(scene.data()), scene.size() * sizeof(float)}, W * 16);

    UnifiedGraphConfig photo{};
    photo.simulate.stock_id              = "portra400";
    photo.simulate.gate_width_mm         = 36.0f;
    photo.simulate.gate_height_mm        = 36.0f * H / W;
    photo.medium                         = SessionMediumKind::ReflectionPaperColor;
    photo.print_tone.mode                = PrintToneMode::Global;
    photo.finishing.surface              = PaperSurfaceFinish::Lustre;
    photo.output_effects.sharpen_amount  = 0.6f;
    photo.output_effects.vignette_amount = -1.0f;

    UnifiedGraphConfig hdr = photo;
    hdr.finishing                  = {};
    hdr.display.transfer           = DisplayTransfer::Linear;
    hdr.display.delivery_intent    = DisplayDeliveryIntent::HDR;
    hdr.display.hdr_headroom_stops = 3.0f;

    UnifiedGraphConfig log{};
    log.simulate.stock_id    = "vision500t";
    log.medium               = SessionMediumKind::DigitalOutput;
    log.digital_output.style = DigitalReferenceStyle::CineonLog;
    log.display.transfer     = DisplayTransfer::Linear;

    UnifiedGraphConfig scan{};
    scan.producer                = ProducerKind::Scan;
    scan.scanner.tier            = ScannerCalibrationTier::Tier2_GuidedSetup;
    scan.scanner.target_stock_id = "vision500t";
    scan.scanner.clear_base_rgb  = {0.95f, 0.95f, 0.95f};
    scan.medium                  = SessionMediumKind::DigitalOutput;
    scan.print_tone.mode         = PrintToneMode::Global;

    const struct { const char* name; const UnifiedGraphConfig& graph; PixelFormat format; uint32_t pixel_bytes; } cases[] = {
        {"photo on paper", photo, PixelFormat::RGBA16Unorm, 8u},
        {"HDR print", hdr, PixelFormat::RGBA32Float, 16u},
        {"Cineon log", log, PixelFormat::RGBA32Float, 16u},
        {"scanned negative", scan, PixelFormat::RGBA16Unorm, 8u},
    };
    uint64_t hash = 0x20A55E5ull;
    for (const auto& c : cases) {
        ++hash;
        const uint32_t rowBytes = W * c.pixel_bytes;
        const auto render = [&](StillSession& session, RoiRect roi, uint32_t rows) {
            auto target = dev.createTexture({W, rows, 1, c.format, TextureDim::Tex2D,
                                             TextureUsage::RenderTarget | TextureUsage::CopySrc, "RowPassOut"});
            EXPECT_TRUE(session.render(sceneTex, hash, c.graph, target, roi).ok, c.name);
            std::vector<uint8_t> bytes(static_cast<size_t>(rowBytes) * rows);
            dev.readbackTexture2D(target, bytes, rowBytes);
            dev.destroyTexture(target);
            return bytes;
        };
        std::vector<uint8_t> whole;
        {
            StillSession session(ctx);
            whole = render(session, {}, H);
        }
        EXPECT_TRUE(std::any_of(whole.begin(), whole.end(), [&](uint8_t b) { return b != whole.front(); }), c.name);
        StillSession session(ctx);
        for (uint32_t pass = 0; pass < kPasses; ++pass) {
            const uint32_t top  = H * pass / kPasses;
            const uint32_t rows = H * (pass + 1) / kPasses - top;
            const auto part = render(session, {0, top, W, rows}, rows);
            EXPECT_TRUE(std::equal(part.begin(), part.end(), whole.begin() + static_cast<size_t>(rowBytes) * top), c.name);
        }
    }
    dev.destroyTexture(sceneTex);
}

// A zoomed-in view renders a cut-out of the scene as its own input. With its place on the frame and the whole
// frame's metering stated, it has to print as the whole frame does: the same grain, paper texture, vignette,
// noise reduction and brightness.
void testFrameWindowPrintsAsPartOfWholeFrame(RenderContext& ctx) {
    std::cout << "--- Test: a cut-out of the frame prints as the whole frame does ---\n";
    auto& dev = ctx.device();
    constexpr uint32_t W = 480, H = 400, X = 90, Y = 150, w = 320, h = 220, kInset = 64;
    const auto input = [&](uint32_t x0, uint32_t y0, uint32_t iw, uint32_t ih) {
        std::vector<float> px(static_cast<size_t>(iw) * ih * 4, 1.0f);
        for (uint32_t y = 0; y < ih; ++y) {
            for (uint32_t x = 0; x < iw; ++x) {
                // Darker towards the top left, so the cut-out meters differently from the frame.
                const float light = 0.04f + 0.36f * (float(x + x0) / W) * (float(y + y0) / H);
                float* p = &px[(static_cast<size_t>(y) * iw + x) * 4];
                p[0] = light; p[1] = light * 0.9f; p[2] = light * 0.75f;
            }
        }
        auto tex = dev.createTexture({iw, ih, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                      TextureUsage::Sampled | TextureUsage::CopyDst, "WindowScene"});
        dev.uploadTexture2D(tex, {reinterpret_cast<const uint8_t*>(px.data()), px.size() * sizeof(float)}, iw * 16);
        return tex;
    };
    auto wholeTex = input(0, 0, W, H), partTex = input(X, Y, w, h);

    UnifiedGraphConfig paper{};
    paper.simulate.stock_id              = "portra400";
    paper.medium                         = SessionMediumKind::ReflectionPaperColor;
    paper.print_tone.mode                = PrintToneMode::Global;
    paper.finishing.surface              = PaperSurfaceFinish::Lustre;
    paper.output_effects.vignette_amount = -1.0f;
    UnifiedGraphConfig mono{};
    mono.simulate.stock_id = "trix400";
    mono.medium            = SessionMediumKind::DigitalOutput;
    UnifiedGraphConfig levels{};
    levels.simulate.stock_id    = "portra400";
    levels.medium               = SessionMediumKind::DigitalOutput;
    levels.digital_output.style = DigitalReferenceStyle::AutoLevels;
    UnifiedGraphConfig scan{};
    scan.producer                = ProducerKind::Scan;
    scan.scanner.tier            = ScannerCalibrationTier::Tier2_GuidedSetup;
    scan.scanner.target_stock_id = "portra400";
    scan.scanner.clear_base_rgb  = {0.95f, 0.7f, 0.5f};
    scan.scanner.chroma_denoise  = 0.6f;
    scan.scanner.luma_denoise    = 0.6f;
    scan.medium                  = SessionMediumKind::DigitalOutput;
    scan.print_tone.mode         = PrintToneMode::Global;

    const struct { const char* name; const UnifiedGraphConfig& graph; } cases[] = {
        {"photo on paper", paper}, {"black and white", mono}, {"Auto Levels", levels}, {"scanned negative", scan},
    };
    uint64_t hash = 0xF1A3E00ull;
    for (const auto& c : cases) {
        UnifiedGraphConfig graph = c.graph;
        StillSession session(ctx);
        const auto render = [&](GpuTextureHandle in, uint32_t iw, uint32_t ih) {
            graph.simulate.gate_width_mm  = 36.0f * iw / W;
            graph.simulate.gate_height_mm = 36.0f * ih / W;
            auto out = dev.createTexture({iw, ih, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                          TextureUsage::RenderTarget | TextureUsage::CopySrc, "WindowOut"});
            const auto r = session.render(in, ++hash, graph, out);
            EXPECT_TRUE(r.ok, std::string(c.name) + ": " + r.error);
            auto px = readbackRGBA8(dev, out, iw, ih);
            dev.destroyTexture(out);
            return px;
        };
        const auto whole = render(wholeTex, W, H);
        const auto tone  = session.lastPrintToneState();
        const auto shift = session.lastDigitalAutoShift();
        const auto distance = [&](const std::vector<uint8_t>& part) {
            double sum = 0.0;
            size_t n = 0;
            for (uint32_t y = kInset; y < h - kInset; ++y)
                for (uint32_t x = kInset; x < w - kInset; ++x)
                    for (uint32_t ch = 0; ch < 3; ++ch, ++n)
                        sum += std::abs(int(part[(size_t(y) * w + x) * 4 + ch]) - int(whole[(size_t(y + Y) * W + x + X) * 4 + ch]));
            return sum / static_cast<double>(n);
        };
        const double alone = distance(render(partTex, w, h));
        graph.frame_window = {X, Y, W, H};
        if (tone.valid) {
            graph.print_tone.use_supplied_state = true;
            graph.print_tone.supplied_state     = tone;
        }
        graph.digital_output.auto_shift_logh         = shift;
        graph.digital_output.has_external_auto_shift = true;
        const double placed = distance(render(partTex, w, h));
        std::cout << "  " << c.name << ": off by " << placed << " codes, " << alone << " without its place and metering\n";
        EXPECT_TRUE(placed < 0.25, c.name);
        EXPECT_TRUE(alone > 1.0, std::string(c.name) + ": the check can tell the two apart");
    }
    dev.destroyTexture(wholeTex);
    dev.destroyTexture(partTex);
}

void testPhase34AuditBlockers(RenderContext& ctx) {
    std::cout << "--- Test 7: Phase 3/4 Audit Blockers (Sibling Isolation, Pinned Stream LUTs, Scan ROI, Mono, DigitalOutput, Mid-Stream Reject) ---\n";
    auto& dev = ctx.device();
    constexpr uint32_t W = 128, H = 128;

    // 4-quadrant test scene (distinct brightness per quadrant for ROI & isolation checks!)
    std::vector<float> quadPix(W * H * 4, 1.0f);
    for (uint32_t y = 0; y < H; ++y) {
        for (uint32_t x = 0; x < W; ++x) {
            float v = (x < W / 2) ? ((y < H / 2) ? 0.05f : 0.18f) : ((y < H / 2) ? 0.45f : 0.90f);
            size_t o = (static_cast<size_t>(y) * W + x) * 4;
            quadPix[o + 0] = v; quadPix[o + 1] = v; quadPix[o + 2] = v;
        }
    }
    auto quadTex = dev.createTexture({W, H, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                      TextureUsage::Sampled | TextureUsage::CopyDst, "QuadScene"});
    dev.uploadTexture2D(quadTex, {reinterpret_cast<const uint8_t*>(quadPix.data()), quadPix.size() * 4}, W * 16);
    auto outFull = dev.createTexture({W, H, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                      TextureUsage::RenderTarget | TextureUsage::CopySrc, "QuadOut"});
    auto outRoi  = dev.createTexture({64, 64, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                      TextureUsage::RenderTarget | TextureUsage::CopySrc, "RoiOut64"});

    // B1: Two sibling StillSessions on one RenderContext NEVER clobber each other's cached DevelopedFilm!
    {
        StillSession sA(ctx), sB(ctx);
        UnifiedGraphConfig gA{}, gB{};
        gA.simulate.stock_id = "vision500t"; gA.simulate.enable_grain = false; gA.medium = SessionMediumKind::TransmissionPrint;
        gB.simulate.stock_id = "provia100f"; gB.simulate.enable_grain = false; gB.medium = SessionMediumKind::DirectView;

        auto rA1 = sA.render(quadTex, 0xB10001ull, gA, outFull);
        auto pxA1 = readbackRGBA8(dev, outFull, W, H);
        auto rB1 = sB.render(quadTex, 0xB10002ull, gB, outFull);
        EXPECT_TRUE(rA1.ok && rB1.ok, "sibling StillSessions initial render ok");

        // Now re-print sA (cache hit!) — MUST reproduce pxA1 identically (not clobbered by sB!)
        auto rA2 = sA.render(quadTex, 0xB10001ull, gA, outFull);
        auto pxA2 = readbackRGBA8(dev, outFull, W, H);
        EXPECT_TRUE(rA2.ok && rA2.developed_cache_hit && pxA1 == pxA2, "Sibling StillSessions isolated (zero handle clobbering)");
    }

    // B2: StreamSession LUTs remain pinned across 70 distinct LUT builds in a sibling StillSession!
    {
        StreamConfig sc{};
        sc.simulate.stock_id = "vision500t"; sc.simulate.enable_grain = false;
        sc.medium = SessionMediumKind::TransmissionPrint;
        sc.transmission_print.print_id = "vision2383";
        sc.enable_temporal_stats = false;
        StreamSession stream(ctx);
        EXPECT_TRUE(stream.prepare(W, H, PixelFormat::RGBA8Unorm, sc), "StreamSession prepare for pin test");
        auto f0 = stream.renderFrame(quadTex, sc, outFull);
        auto px0 = readbackRGBA8(dev, outFull, W, H);

        // Hammer LUT cache with 70 unique backlight Kelvin values (> 64 cache capacity!)
        StillSession hammer(ctx);
        UnifiedGraphConfig gh{};
        gh.simulate.stock_id = "vision500t"; gh.simulate.enable_grain = false; gh.medium = SessionMediumKind::DirectView;
        for (int k = 0; k < 70; ++k) {
            gh.direct_view.backlight_kelvin = 3000.0f + 40.0f * static_cast<float>(k);
            EXPECT_TRUE(hammer.render(quadTex, 0x700001ull, gh, outFull).ok, "LRU pressure render");
        }
        auto f1 = stream.renderFrame(quadTex, sc, outFull);
        auto px1 = readbackRGBA8(dev, outFull, W, H);
        EXPECT_TRUE(f0.ok && f1.ok && px0 == px1, "StreamSession pinned LUTs survive 70-LUT eviction pressure bit-exact");

        // B7: Mid-stream config changes MUST be rejected (ok == false), never silently ignored!
        StreamConfig badStock = sc; badStock.simulate.stock_id = "provia100f";
        EXPECT_TRUE(!stream.renderFrame(quadTex, badStock, outFull).ok, "StreamSession rejects mid-stream stock_id change");
        StreamConfig badMed = sc; badMed.medium = SessionMediumKind::DirectView;
        EXPECT_TRUE(!stream.renderFrame(quadTex, badMed, outFull).ok, "StreamSession rejects mid-stream medium change");
        StreamConfig badPr = sc; badPr.transmission_print.print_id = "nonexistent";
        EXPECT_TRUE(!stream.renderFrame(quadTex, badPr, outFull).ok, "StreamSession rejects mid-stream print_id change");
        stream.releaseResources();
    }

    // B3 & B4: Scan-producer ROI at (64,64,64,64) matches full bottom-right crop AND DigitalOutput respects paper_grade!
    {
        StillSession scanSess(ctx);
        UnifiedGraphConfig gs{};
        gs.producer = ProducerKind::Scan;
        gs.scanner.tier = ScannerCalibrationTier::Tier2_GuidedSetup;
        gs.scanner.target_stock_id = "vision500t";
        gs.scanner.clear_base_rgb = {0.95f, 0.95f, 0.95f};
        gs.medium = SessionMediumKind::DigitalOutput;
        gs.digital_output.paper_grade = 1.0f;

        auto rFull = scanSess.render(quadTex, 0x5CA0001ull, gs, outFull);
        auto fullPx = readbackRGBA8(dev, outFull, W, H);
        auto rRoi = scanSess.render(quadTex, 0x5CA0001ull, gs, outRoi, {64, 64, 64, 64});
        auto roiPx = readbackRGBA8(dev, outRoi, 64, 64);
        EXPECT_TRUE(rFull.ok && rRoi.ok, "Scan-producer full & ROI(64,64,64,64) DigitalOutput ok");
        uint32_t maxRoiDiff = 0;
        for (uint32_t y = 0; y < 64; ++y)
            for (uint32_t x = 0; x < 64; ++x)
                for (int c = 0; c < 3; ++c)
                    maxRoiDiff = std::max<uint32_t>(maxRoiDiff,
                        static_cast<uint32_t>(std::abs(int(roiPx[(y * 64 + x) * 4 + c]) - int(fullPx[((y + 64) * W + (x + 64)) * 4 + c]))));
        EXPECT_TRUE(maxRoiDiff == 0u, "Scan ROI(64,64,64,64) matches bottom-right quadrant bit-exact (not top-left!)");

        // Verify DigitalOutput paper_grade actually changes contrast on Scan producer (not silently replaced by DirectView!)
        gs.digital_output.paper_grade = 2.2f;
        auto rGrade = scanSess.render(quadTex, 0x5CA0001ull, gs, outFull);
        auto gradePx = readbackRGBA8(dev, outFull, W, H);
        EXPECT_TRUE(rGrade.ok && gradePx != fullPx, "Scan DigitalOutput honors paper_grade (not DirectView fallback)");

        // Arbitrary preview-scale resize (128x128 -> 64x64 with empty ROI)
        auto rPrev = scanSess.render(quadTex, 0x5CA0001ull, gs, outRoi, {});
        auto prevPx = readbackRGBA8(dev, outRoi, 64, 64);
        EXPECT_TRUE(rPrev.ok && prevPx[(16 * 64 + 16) * 4 + 1] != prevPx[(48 * 64 + 48) * 4 + 1],
                    "Preview-scale target (empty ROI, target != input) resamples whole frame cleanly");
    }

    // B5: B&W MonoSilver renders positive tonal separation across DirectView, DigitalOutput, TransmissionPrint & RA-4 Paper (Still & Stream)!
    {
        StillSession monoSess(ctx);
        UnifiedGraphConfig gm{};
        gm.simulate.stock_id = "hp5plus400"; gm.simulate.enable_grain = false;
        gm.medium = SessionMediumKind::DirectView;
        auto rDv = monoSess.render(quadTex, 0xB00001ull, gm, outFull);
        auto dvPx = readbackRGBA8(dev, outFull, W, H);
        EXPECT_TRUE(rDv.ok && dvPx[(32 * W + 32) * 4 + 1] != dvPx[(96 * W + 96) * 4 + 1],
                    "MonoSilver DirectView renders non-flat tonal separation");

        gm.medium = SessionMediumKind::DigitalOutput;
        auto rDg = monoSess.render(quadTex, 0xB00001ull, gm, outFull);
        auto dgPx = readbackRGBA8(dev, outFull, W, H);
        EXPECT_TRUE(rDg.ok && dgPx[(96 * W + 96) * 4 + 1] > dgPx[(32 * W + 32) * 4 + 1] + 50,
                    "MonoSilver DigitalOutput renders positive tonal separation");

        gm.medium = SessionMediumKind::TransmissionPrint;
        auto rTp = monoSess.render(quadTex, 0xB00001ull, gm, outFull);
        auto tpPx = readbackRGBA8(dev, outFull, W, H);
        EXPECT_TRUE(rTp.ok && tpPx[(96 * W + 96) * 4 + 1] > tpPx[(32 * W + 32) * 4 + 1] + 40,
                    "MonoSilver TransmissionPrint renders positive tonal separation");

        StreamConfig sm{};
        sm.simulate = gm.simulate; sm.medium = SessionMediumKind::TransmissionPrint; sm.enable_temporal_stats = false;
        StreamSession monoStream(ctx);
        EXPECT_TRUE(monoStream.prepare(W, H, PixelFormat::RGBA8Unorm, sm),
                    "StreamSession MonoSilver TransmissionPrint prepare");
        auto rTpStr = monoStream.renderFrame(quadTex, sm, outFull);
        auto tpStrPx = readbackRGBA8(dev, outFull, W, H);
        uint32_t tpDiff = 0;
        for (size_t i = 0; i < tpPx.size(); ++i) {
            tpDiff = std::max(tpDiff, static_cast<uint32_t>(std::abs(int(tpPx[i]) - int(tpStrPx[i]))));
        }
        EXPECT_TRUE(rTpStr.ok && tpDiff <= 2u, "StreamSession MonoSilver TransmissionPrint matches StillSession within <= 2/255");
        monoStream.releaseResources();

        gm.medium = SessionMediumKind::ReflectionPaperColor;
        auto rRa4 = monoSess.render(quadTex, 0xB00001ull, gm, outFull);
        auto ra4Px = readbackRGBA8(dev, outFull, W, H);
        EXPECT_TRUE(rRa4.ok && ra4Px[(96 * W + 96) * 4 + 1] > ra4Px[(32 * W + 32) * 4 + 1] + 40,
                    "MonoSilver ReflectionPaperColor renders positive tonal separation");

        // Variable-contrast paper streams like the still prints it: unfiltered, then a hard (magenta) grade
        // with preflash and detail hold.
        auto vcStillVsStream = [&](float magenta, float preflash, float detail, uint32_t& diffOut,
                                   std::vector<uint8_t>& stillOut) {
            VcEnlargerPassConfig pass{};
            pass.enlarger_kelvin = 3200.0f;
            pass.exposure_stops = 0.4f;
            pass.preflash_linear_h = preflash;
            for (size_t w = 0; w < kSpectralBands; ++w) {
                const float nm = 380.0f + 5.0f * static_cast<float>(w);
                const float g = std::exp(-0.5f * ((nm - 550.0f) / 45.0f) * ((nm - 550.0f) / 45.0f));
                pass.filter_transmittance[w] = std::pow(10.0f, -magenta * g);
            }
            UnifiedGraphConfig gv{};
            gv.simulate = gm.simulate;
            gv.medium = SessionMediumKind::ReflectionPaperVC;
            gv.paper_vc.paper_id = "vc_bw_multigrade";
            gv.paper_vc.shadow_detail = detail;
            gv.paper_vc.highlight_detail = detail;
            gv.vc_passes = {pass};
            auto rStill = monoSess.render(quadTex, 0xB00001ull, gv, outFull);
            stillOut = readbackRGBA8(dev, outFull, W, H);

            StreamConfig sv{};
            sv.simulate = gv.simulate;
            sv.medium = SessionMediumKind::ReflectionPaperVC;
            sv.enable_temporal_stats = false;
            sv.paper_vc = gv.paper_vc;
            sv.vc_pass = pass;
            StreamSession vcStream(ctx);
            const bool prepOk = vcStream.prepare(W, H, PixelFormat::RGBA8Unorm, sv);
            auto rStr = prepOk ? vcStream.renderFrame(quadTex, sv, outFull) : StreamFrameResult{};
            auto strPx = readbackRGBA8(dev, outFull, W, H);
            diffOut = 0;
            for (size_t i = 0; i < stillOut.size(); ++i) {
                diffOut = std::max(diffOut, static_cast<uint32_t>(std::abs(int(stillOut[i]) - int(strPx[i]))));
            }
            vcStream.releaseResources();
            return rStill.ok && prepOk && rStr.ok;
        };
        uint32_t vcDiff = 0, vcHardDiff = 0;
        std::vector<uint8_t> vcPx, vcHardPx;
        const bool vcOk = vcStillVsStream(0.0f, 0.0f, 0.0f, vcDiff, vcPx);
        EXPECT_TRUE(vcOk && vcPx[(96 * W + 96) * 4 + 1] > vcPx[(32 * W + 32) * 4 + 1] + 40,
                    "MonoSilver ReflectionPaperVC renders positive tonal separation");
        EXPECT_TRUE(vcOk && vcDiff <= 2u, "StreamSession ReflectionPaperVC matches StillSession within <= 2/255");
        const bool vcHardOk = vcStillVsStream(0.8f, 0.002f, 0.5f, vcHardDiff, vcHardPx);
        EXPECT_TRUE(vcHardOk && vcHardDiff <= 2u,
                    "StreamSession ReflectionPaperVC (magenta filter, preflash, detail) matches StillSession within <= 2/255");
        EXPECT_TRUE(vcHardOk && vcHardPx != vcPx, "ReflectionPaperVC filter grade changes the print");
        std::cout << "  ReflectionPaperVC stream vs still: unfiltered " << vcDiff << "/255, graded " << vcHardDiff << "/255\n";
    }

    // B6: StreamSession DigitalOutput matches StillSession DigitalOutput within <= 2/255!
    {
        StillSession stSess(ctx);
        UnifiedGraphConfig gd{};
        gd.simulate.stock_id = "vision500t"; gd.simulate.enable_grain = false;
        gd.medium = SessionMediumKind::DigitalOutput;
        auto rStill = stSess.render(quadTex, 0xD160001ull, gd, outFull);
        auto pxStill = readbackRGBA8(dev, outFull, W, H);

        StreamConfig sd{};
        sd.simulate = gd.simulate; sd.medium = SessionMediumKind::DigitalOutput; sd.enable_temporal_stats = false;
        StreamSession strSess(ctx);
        EXPECT_TRUE(strSess.prepare(W, H, PixelFormat::RGBA8Unorm, sd), "StreamSession DigitalOutput prepare");
        auto rStr = strSess.renderFrame(quadTex, sd, outFull);
        auto pxStr = readbackRGBA8(dev, outFull, W, H);
        uint32_t maxDiff = 0;
        size_t worstIdx = 0;
        for (size_t i = 0; i < pxStill.size(); ++i) {
            uint32_t d = static_cast<uint32_t>(std::abs(int(pxStill[i]) - int(pxStr[i])));
            if (d > maxDiff) { maxDiff = d; worstIdx = i; }
        }
        if (maxDiff > 2u || !rStill.ok || !rStr.ok) {
            std::cerr << "  [DIAG B6] rStill=" << rStill.ok << " rStr=" << rStr.ok
                      << " maxDiff=" << maxDiff << " at idx=" << worstIdx
                      << " still=" << int(pxStill[worstIdx]) << " str=" << int(pxStr[worstIdx]) << "\n";
        }
        EXPECT_TRUE(rStill.ok && rStr.ok && maxDiff <= 2u, "StreamSession DigitalOutput matches StillSession within <= 2/255");
        strSess.releaseResources();
    }

    // B6b: Graded Print rolls a bright blue off under white, in its own colour, on stills and streams alike!
    {
        auto greyTex = uploadUniformRGBA32F(dev, W, H, 0.18f, 0.18f, 0.18f, "B6bGrey");
        auto skyTex  = uploadUniformRGBA32F(dev, W, H, 0.681f, 0.875f, 1.400f, "B6bSky");
        UnifiedGraphConfig gd{};
        gd.simulate.stock_id = "vision500t"; gd.simulate.enable_grain = false; gd.simulate.enable_halation = false;
        gd.medium = SessionMediumKind::DigitalOutput;
        const size_t mid = (static_cast<size_t>(H / 2) * W + W / 2) * 4u;
        StillSession stSess(ctx);
        auto still = [&](GpuTextureHandle tex, uint64_t key, DigitalReferenceStyle style) {
            gd.digital_output.style = style;
            EXPECT_TRUE(stSess.render(tex, key, gd, outFull).ok, "B6b still render ok");
            auto px = readbackRGBA8(dev, outFull, W, H);
            return std::array<int, 3>{px[mid], px[mid + 1u], px[mid + 2u]};
        };
        const auto greyRef = still(greyTex, 0xD160002ull, DigitalReferenceStyle::ReferenceExposure);
        const auto greyGrd = still(greyTex, 0xD160002ull, DigitalReferenceStyle::GradedPrint);
        const auto skyRef  = still(skyTex, 0xD160003ull, DigitalReferenceStyle::ReferenceExposure);
        const auto skyGrd  = still(skyTex, 0xD160003ull, DigitalReferenceStyle::GradedPrint);
        EXPECT_TRUE(std::abs(greyGrd[1] - greyRef[1]) <= 3, "B6b: Graded Print keeps mid-grey");
        EXPECT_TRUE(skyGrd[1] + 5 < skyRef[1], "B6b: Graded Print holds a bright sky under Reference Exposure's");
        EXPECT_TRUE(skyGrd[2] * skyRef[0] > skyRef[2] * skyGrd[0], "B6b: Graded Print's bright sky is more saturated");

        StreamConfig sd{};
        sd.simulate = gd.simulate; sd.medium = SessionMediumKind::DigitalOutput; sd.enable_temporal_stats = false;
        sd.digital_output.style = DigitalReferenceStyle::GradedPrint;
        StreamSession strSess(ctx);
        EXPECT_TRUE(strSess.prepare(W, H, PixelFormat::RGBA8Unorm, sd), "B6b stream prepare");
        EXPECT_TRUE(strSess.renderFrame(skyTex, sd, outFull).ok, "B6b stream render ok");
        auto pxStr = readbackRGBA8(dev, outFull, W, H);
        for (size_t c = 0; c < 3u; ++c) {
            EXPECT_TRUE(std::abs(int(pxStr[mid + c]) - skyGrd[c]) <= 2, "B6b: stream matches still within <= 2/255");
        }
        std::cout << "  B6b sky: reference " << skyRef[0] << "," << skyRef[1] << "," << skyRef[2]
                  << " graded " << skyGrd[0] << "," << skyGrd[1] << "," << skyGrd[2] << "\n";
        strSess.releaseResources();
        dev.destroyTexture(skyTex);
        dev.destroyTexture(greyTex);
    }

    // M13: FilmFinishing preserves HDR > 1.0 with surface texture active & ROI-invariant easel border!
    {
        auto hdrIn = uploadUniformRGBA32F(dev, 32, 32, 2.5f, 2.5f, 2.5f, "FinHdrIn");
        auto hdrOut = dev.createTexture({32, 32, 1, PixelFormat::RGBA16Float, TextureDim::Tex2D,
                                         TextureUsage::RenderTarget | TextureUsage::CopySrc, "FinHdrOut"});
        FilmFinishingConfig fc{};
        fc.surface = PaperSurfaceFinish::MatteRag;
        fc.border_fraction = 0.1f;
        // Center ROI (64,64) inside 160x160 full frame -> border MUST NOT appear inside center tile!
        EXPECT_TRUE(ctx.finishingPipeline().apply(hdrIn, fc, hdrOut, nullptr, 160, 160, 64, 64), "FilmFinishing HDR + center ROI");
        std::vector<uint16_t> hraw(32 * 32 * 4);
        dev.readbackTexture2D(hdrOut, {reinterpret_cast<uint8_t*>(hraw.data()), hraw.size() * 2}, 32 * 8);
        // Decode corner pixel (0,0) FP16: MUST stay HDR (~2.5) rather than clipped to 1.0 or painted with easel border!
        auto h2f = [](uint16_t h) {
            uint32_t sign = (uint32_t(h & 0x8000u) << 16);
            uint32_t exp  = (h >> 10) & 0x1Fu;
            uint32_t mant = h & 0x03FFu;
            uint32_t bits = sign | ((exp + 112u) << 23) | (mant << 13);
            float f = 0.0f; std::memcpy(&f, &bits, 4); return f;
        };
        EXPECT_TRUE(h2f(hraw[0]) > 2.2f, "FilmFinishing preserves HDR > 1.0 with texture & skips easel border inside interior ROI");
        dev.destroyTexture(hdrIn);
        dev.destroyTexture(hdrOut);
    }

    // B-A: Ilfochrome positive-working papers render identically (<= 2/255) in Still & Stream (never flat!)
    if (ctx.pack().resolveReflectionPaper("ilfochrome-cps-1k").has_value()) {
        StillSession stSess(ctx);
        UnifiedGraphConfig gi{};
        gi.simulate.stock_id = "provia100f"; gi.simulate.enable_grain = false;
        gi.medium = SessionMediumKind::ReflectionPaperColor;
        gi.paper_color.paper_id = "ilfochrome-cps-1k";
        auto rSt = stSess.render(quadTex, 0x11F00001ull, gi, outFull);
        auto pxSt = readbackRGBA8(dev, outFull, W, H);

        StreamConfig si{};
        si.simulate = gi.simulate; si.medium = SessionMediumKind::ReflectionPaperColor;
        si.paper_color = gi.paper_color; si.enable_temporal_stats = false;
        StreamSession strSess(ctx);
        EXPECT_TRUE(strSess.prepare(W, H, PixelFormat::RGBA8Unorm, si), "B-A: Stream Ilfochrome prepare");
        auto rStr = strSess.renderFrame(quadTex, si, outFull);
        auto pxStr = readbackRGBA8(dev, outFull, W, H);
        uint32_t maxDiff = 0; uint8_t minV = 255, maxV = 0;
        for (size_t i = 0; i < pxSt.size(); i += 4) {
            for (int c = 0; c < 3; ++c) {
                maxDiff = std::max<uint32_t>(maxDiff, static_cast<uint32_t>(std::abs(int(pxSt[i+c]) - int(pxStr[i+c]))));
                minV = std::min(minV, pxStr[i+c]); maxV = std::max(maxV, pxStr[i+c]);
            }
        }
        EXPECT_TRUE(rSt.ok && rStr.ok && maxDiff <= 2u && (maxV - minV) > 80,
                    "B-A: Stream Ilfochrome matches Still (<= 2/255) with full tonal range");
        strSess.releaseResources();
    }

    // B-B: StreamSession honors custom_printer_lamp AND rejects mid-stream custom lamp changes!
    {
        Spectrum81 redLamp = gaussianSpectrum(650.0f, 30.0f, 1.0f);
        StillSession stSess(ctx);
        UnifiedGraphConfig gl{};
        gl.simulate.stock_id = "vision500t"; gl.simulate.enable_grain = false;
        gl.medium = SessionMediumKind::TransmissionPrint;
        gl.transmission_print.print_id = "vision2383";
        gl.transmission_print.use_custom_printer_lamp = true;
        gl.transmission_print.custom_printer_lamp = redLamp;
        auto rSt = stSess.render(quadTex, 0xC0570001ull, gl, outFull);
        auto pxSt = readbackRGBA8(dev, outFull, W, H);

        StreamConfig sl{};
        sl.simulate = gl.simulate; sl.medium = SessionMediumKind::TransmissionPrint;
        sl.transmission_print = gl.transmission_print; sl.enable_temporal_stats = false;
        StreamSession strSess(ctx);
        EXPECT_TRUE(strSess.prepare(W, H, PixelFormat::RGBA8Unorm, sl), "B-B: Stream custom printer lamp prepare");
        auto rStr = strSess.renderFrame(quadTex, sl, outFull);
        auto pxStr = readbackRGBA8(dev, outFull, W, H);
        uint32_t maxDiff = 0;
        for (size_t i = 0; i < pxSt.size(); ++i)
            maxDiff = std::max<uint32_t>(maxDiff, static_cast<uint32_t>(std::abs(int(pxSt[i]) - int(pxStr[i]))));
        EXPECT_TRUE(rSt.ok && rStr.ok && maxDiff <= 2u, "B-B: Stream custom printer lamp matches Still <= 2/255");

        StreamConfig slToggle = sl;
        slToggle.transmission_print.use_custom_printer_lamp = false;
        EXPECT_TRUE(!strSess.renderFrame(quadTex, slToggle, outFull).ok, "B-B: Stream rejects mid-stream custom lamp toggle");
        StreamConfig slShift = sl;
        slShift.transmission_print.custom_printer_lamp = gaussianSpectrum(450.0f, 30.0f, 1.0f);
        EXPECT_TRUE(!strSess.renderFrame(quadTex, slShift, outFull).ok, "B-B: Stream rejects mid-stream custom lamp spectrum edit");
        strSess.releaseResources();
    }

    // B-C: Push processing + DigitalOutput matches between StillSession and StreamSession (unpushed gamma anchor!)
    if (ctx.pack().resolveFilmStock("portra400", 1.0f).has_value()) {
        StillSession stSess(ctx);
        UnifiedGraphConfig gp{};
        gp.simulate.stock_id = "portra400"; gp.simulate.push_pull_stops = 1.0f; gp.simulate.enable_grain = false;
        gp.medium = SessionMediumKind::DigitalOutput;
        auto rSt = stSess.render(quadTex, 0x50540001ull, gp, outFull);
        auto pxSt = readbackRGBA8(dev, outFull, W, H);

        StreamConfig sp{};
        sp.simulate = gp.simulate; sp.medium = SessionMediumKind::DigitalOutput; sp.enable_temporal_stats = false;
        StreamSession strSess(ctx);
        EXPECT_TRUE(strSess.prepare(W, H, PixelFormat::RGBA8Unorm, sp), "B-C: Stream push+1 DigitalOutput prepare");
        auto rStr = strSess.renderFrame(quadTex, sp, outFull);
        auto pxStr = readbackRGBA8(dev, outFull, W, H);
        uint32_t maxDiff = 0;
        for (size_t i = 0; i < pxSt.size(); ++i)
            maxDiff = std::max<uint32_t>(maxDiff, static_cast<uint32_t>(std::abs(int(pxSt[i]) - int(pxStr[i]))));
        EXPECT_TRUE(rSt.ok && rStr.ok && maxDiff <= 2u, "B-C: Stream push+1 DigitalOutput matches Still <= 2/255");
        strSess.releaseResources();
    }

    // StillSession ROI with sharpening ON matches full-frame crop to 0/255 across DirectView, DigitalOutput, TransmissionPrint!
    {
        StillSession roiFxSess(ctx);
        for (auto med : {SessionMediumKind::DirectView, SessionMediumKind::DigitalOutput, SessionMediumKind::TransmissionPrint}) {
            UnifiedGraphConfig gf{};
            gf.simulate.stock_id = "vision500t"; gf.simulate.enable_grain = false;
            gf.medium = med;
            gf.output_effects.sharpen_amount   = 0.8f;
            gf.output_effects.sharpen_sigma_px = 2.0f;
            auto rFull = roiFxSess.render(quadTex, 0x5E550F01ull, gf, outFull);
            auto fullPx = readbackRGBA8(dev, outFull, W, H);
            auto rRoi  = roiFxSess.render(quadTex, 0x5E550F01ull, gf, outRoi, {32, 32, 64, 64});
            auto roiPx = readbackRGBA8(dev, outRoi, 64, 64);
            uint32_t maxErr = 0;
            for (uint32_t y = 0; y < 64; ++y)
                for (uint32_t x = 0; x < 64; ++x)
                    for (int c = 0; c < 3; ++c)
                        maxErr = std::max<uint32_t>(maxErr, static_cast<uint32_t>(std::abs(
                            int(roiPx[(y * 64 + x) * 4 + c]) - int(fullPx[((y + 32) * W + (x + 32)) * 4 + c]))));
            EXPECT_TRUE(rFull.ok && rRoi.ok && maxErr == 0u, "StillSession ROI w/ sharpening matches full crop to 0/255");
        }
    }

    // B-F + non-renderable Stream target rejection (C++ level):
    {
        auto lensOut = dev.createTexture({W, H, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                          TextureUsage::Sampled | TextureUsage::Storage, "LensInfOut"});
        FilmLensConfig lc{};
        lc.bloom_strength = 0.5f;
        lc.bloom_sigma_px = std::numeric_limits<float>::infinity();
        EXPECT_TRUE(ctx.lensPipeline().apply(quadTex, lc, lensOut), "B-F: FilmLens sanitizes Inf bloom_sigma_px (0 UBSan)");
        lc.bloom_sigma_px = 1e9f;
        EXPECT_TRUE(ctx.lensPipeline().apply(quadTex, lc, lensOut), "B-F: FilmLens sanitizes 1e9 bloom_sigma_px (0 UBSan)");
        dev.destroyTexture(lensOut);

        StreamConfig sr{};
        sr.simulate.stock_id = "vision500t"; sr.medium = SessionMediumKind::DirectView;
        StreamSession badFmtStream(ctx);
        EXPECT_TRUE(!badFmtStream.prepare(W, H, PixelFormat::R32Float, sr), "StreamSession::prepare rejects R32Float target");
        EXPECT_TRUE(!badFmtStream.prepare(W, H, PixelFormat::RGBA16Uint, sr), "StreamSession::prepare rejects RGBA16Uint target");
    }

    // B-G: StreamSession halation MUST match StillSession within <= 2/255 at non-multiple sizes > 1024 px (1366x768 & DCI Flat 1998x1080)!
    {
        const std::string haloStock = ctx.pack().resolveFilmStock("cinestill800t").has_value() ? "cinestill800t" : "vision500t";
        for (auto [HW, HH] : std::array<std::pair<uint32_t, uint32_t>, 2>{{{1366u, 768u}, {1998u, 1080u}}}) {
            std::vector<float> harsh(static_cast<size_t>(HW) * HH * 4, 0.02f);
            for (uint32_t y = 0; y < HH; ++y) {
                for (uint32_t x = 0; x < HW; ++x) {
                    size_t i = (static_cast<size_t>(y) * HW + x) * 4;
                    harsh[i + 3] = 1.0f;
                    // Sharp HDR specular bar + 1-px pinpoint highlights that previously triggered ResampleLinear overlap/skip flicker
                    if ((x >= HW / 2 - 4 && x <= HW / 2 + 4 && y >= HH / 3 && y <= 2 * HH / 3) ||
                        (x == HW / 4 && y == HH / 2)) {
                        harsh[i + 0] = 18.0f; harsh[i + 1] = 16.0f; harsh[i + 2] = 12.0f;
                    }
                }
            }
            auto hScene = dev.createTexture({HW, HH, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                             TextureUsage::Sampled | TextureUsage::CopyDst, "BgHaloScene"});
            dev.uploadTexture2D(hScene, {reinterpret_cast<const uint8_t*>(harsh.data()), harsh.size() * 4}, HW * 16);
            auto hOut = dev.createTexture({HW, HH, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                           TextureUsage::RenderTarget | TextureUsage::CopySrc, "BgHaloOut"});

            UnifiedGraphConfig gSt{};
            gSt.simulate.stock_id = haloStock;
            gSt.simulate.enable_grain = false;
            gSt.simulate.enable_halation = true;
            gSt.medium = SessionMediumKind::TransmissionPrint;
            gSt.transmission_print.print_id = "vision2383";
            StillSession stHalo(ctx);
            auto rSt = stHalo.render(hScene, 0xB6000001ull + HW, gSt, hOut);
            auto pxSt = readbackRGBA8(dev, hOut, HW, HH);

            StreamConfig sCfg{};
            sCfg.simulate = gSt.simulate;
            sCfg.medium = SessionMediumKind::TransmissionPrint;
            sCfg.transmission_print = gSt.transmission_print;
            sCfg.enable_temporal_stats = false;
            StreamSession strHalo(ctx);
            EXPECT_TRUE(strHalo.prepare(HW, HH, PixelFormat::RGBA8Unorm, sCfg), "B-G: Stream non-multiple halo prepare");
            auto rStr = strHalo.renderFrame(hScene, sCfg, hOut);
            auto pxStr = readbackRGBA8(dev, hOut, HW, HH);
            strHalo.releaseResources();

            uint32_t maxD = 0;
            for (size_t i = 0; i < pxSt.size(); ++i) {
                maxD = std::max<uint32_t>(maxD, static_cast<uint32_t>(std::abs(int(pxSt[i]) - int(pxStr[i]))));
            }
            EXPECT_TRUE(rSt.ok && rStr.ok && maxD <= 2u,
                        "B-G: Stream halation matches Still within <= 2/255 at non-multiple sizes > 1024 px");
            dev.destroyTexture(hScene);
            dev.destroyTexture(hOut);
        }

        // >4096 px exact halation box average (stride = 8 at 5120 px): 1-px specular MUST NEVER be skipped!
        {
            const uint32_t BW = 5120u, BH = 128u;
            auto sc = dev.createTexture({BW, BH, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                         TextureUsage::Sampled | TextureUsage::CopyDst, "Halo5KScene"});
            auto out = dev.createTexture({BW, BH, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                          TextureUsage::RenderTarget | TextureUsage::CopySrc, "Halo5KOut"});
            UnifiedGraphConfig g5k{};
            g5k.simulate.stock_id = haloStock;
            g5k.simulate.enable_grain = false;
            g5k.simulate.enable_mtf = false;
            g5k.simulate.enable_dir = false;
            g5k.simulate.enable_halation = true;
            g5k.simulate.halation_return_ratio = 0.15f;
            g5k.medium = SessionMediumKind::TransmissionPrint;
            g5k.transmission_print.print_id = "vision2383";

            double minGlow = 1e9, maxGlow = 0.0;
            for (uint32_t off = 0; off < 8u; ++off) {
                std::vector<float> buf(static_cast<size_t>(BW) * BH * 4, 0.0f);
                for (size_t i = 0; i < static_cast<size_t>(BW) * BH; ++i) buf[i * 4 + 3] = 1.0f;
                const uint32_t sx = 2560u + off, sy = 64u + (off & 7u);
                size_t si = (static_cast<size_t>(sy) * BW + sx) * 4;
                buf[si + 0] = 60.0f; buf[si + 1] = 50.0f; buf[si + 2] = 40.0f;
                dev.uploadTexture2D(sc, {reinterpret_cast<const uint8_t*>(buf.data()), buf.size() * 4}, BW * 16);

                StillSession st5k(ctx);
                auto r = st5k.render(sc, 0x51200001ull + off, g5k, out);
                EXPECT_TRUE(r.ok, ">4096 px halation Still render ok");
                auto px = readbackRGBA8(dev, out, BW, BH);
                double sumR = 0.0;
                for (uint32_t y = sy - 20; y <= sy + 20; ++y) {
                    for (uint32_t x = sx - 20; x <= sx + 20; ++x) {
                        if (x == sx && y == sy) continue;
                        sumR += px[(static_cast<size_t>(y) * BW + x) * 4 + 0];
                    }
                }
                minGlow = std::min(minGlow, sumR);
                maxGlow = std::max(maxGlow, sumR);
            }
            EXPECT_TRUE(minGlow > 500.0 && maxGlow < minGlow * 1.25,
                        "UpstreamExpose >4096 px (stride=8) never skips 1-px specular pixels across all 8 block offsets");
            dev.destroyTexture(out);
            dev.destroyTexture(sc);
        }

        // B-H: StreamSession pinned grain atlas MUST survive sibling StillSession renders (>2-slot pitch LRU eviction)
        // and clearCache() calls without dangling handles or GPU submit failures.
        {
            StreamConfig sc{};
            sc.simulate.stock_id = "vision500t";
            sc.simulate.enable_grain = true;
            sc.simulate.grain_scale = 1.0f;
            sc.medium = SessionMediumKind::DigitalOutput;
            sc.enable_temporal_stats = false;
            sc.freeze_grain = true;
            sc.base_frame_seed = 777u;

            StreamSession strPin(ctx);
            EXPECT_TRUE(strPin.prepare(W, H, PixelFormat::RGBA8Unorm, sc), "B-H: Stream prepare with grain");
            auto f0 = strPin.renderFrame(quadTex, sc, outFull);
            EXPECT_TRUE(f0.ok, "B-H: Stream frame 0 ok");
            auto px0 = readbackRGBA8(dev, outFull, W, H);

            const uint64_t buildsBeforeSibling = ctx.runtime().grainEngine().pitchBuilds();
            // Render 3 distinct grain pitches via sibling StillSession to churn the 2-slot pitch LRU,
            // plus clearCache() as in memory-trim paths.
            StillSession siblingStill(ctx);
            for (float sz : {0.5f, 1.5f, 2.5f}) {
                UnifiedGraphConfig sg{};
                sg.simulate.stock_id = "vision500t";
                sg.simulate.enable_grain = true;
                sg.simulate.grain_size_scale = sz;
                sg.medium = SessionMediumKind::DigitalOutput;
                auto sr = siblingStill.render(quadTex, 0xB8000000ull + static_cast<uint64_t>(sz * 100.0f), sg, outFull);
                EXPECT_TRUE(sr.ok, "B-H: sibling StillSession grain render ok");
            }
            ctx.runtime().grainEngine().clearCache();
            const uint64_t buildsBeforeResume = ctx.runtime().grainEngine().pitchBuilds();

            auto f1 = strPin.renderFrame(quadTex, sc, outFull);
            EXPECT_TRUE(f1.ok, "B-H: Stream frame 1 survives sibling LRU churn & clearCache without GPU submit failure");
            auto px1 = readbackRGBA8(dev, outFull, W, H);
            uint32_t maxDiff = 0;
            for (size_t i = 0; i < px0.size(); ++i) {
                maxDiff = std::max<uint32_t>(maxDiff, static_cast<uint32_t>(std::abs(int(px0[i]) - int(px1[i]))));
            }
            EXPECT_TRUE(maxDiff == 0u, "B-H: Stream frame 1 is bit-exact with frame 0 after sibling eviction pressure");
            EXPECT_TRUE(ctx.runtime().grainEngine().pitchBuilds() == buildsBeforeResume &&
                        buildsBeforeResume > buildsBeforeSibling,
                        "B-H: Pinned stream grain atlas required 0 rebuilds on resume");
            strPin.releaseResources();
        }

        // N1: Extreme downscale (2048x2048 -> 1x1) chains bounded <= 16x ResampleLinear passes accurately
        {
            const uint32_t DW = 2048u, DH = 2048u;
            auto bigUni = uploadUniformRGBA32F(dev, DW, DH, 0.18f, 0.18f, 0.18f, "N1BigUniform");
            auto out1x1 = dev.createTexture({1u, 1u, 1u, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                             TextureUsage::RenderTarget | TextureUsage::CopySrc, "N1Out1x1"});
            auto outRef = dev.createTexture({64u, 64u, 1u, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                             TextureUsage::RenderTarget | TextureUsage::CopySrc, "N1OutRef"});
            UnifiedGraphConfig gn1{};
            gn1.simulate.stock_id = "vision500t";
            gn1.simulate.enable_grain = false; gn1.simulate.enable_mtf = false;
            gn1.simulate.enable_halation = false; gn1.simulate.enable_dir = false;
            gn1.medium = SessionMediumKind::DigitalOutput;
            StillSession stN1(ctx);
            EXPECT_TRUE(stN1.render(bigUni, 0xA1000001ull, gn1, out1x1).ok, "N1: 2048x2048 -> 1x1 chained downscale ok");
            EXPECT_TRUE(stN1.render(bigUni, 0xA1000001ull, gn1, outRef).ok, "N1: 2048x2048 -> 64x64 ref downscale ok");
            auto p1 = readbackRGBA8(dev, out1x1, 1u, 1u);
            auto pr = readbackRGBA8(dev, outRef, 64u, 64u);
            size_t mid = (32u * 64u + 32u) * 4u;
            uint32_t maxD = 0;
            for (int c = 0; c < 3; ++c)
                maxD = std::max<uint32_t>(maxD, static_cast<uint32_t>(std::abs(int(p1[c]) - int(pr[mid + c]))));
            EXPECT_TRUE(maxD <= 1u, "N1: 2048x2048 -> 1x1 chained ResampleLinear matches 64x64 within <= 1/255");
            dev.destroyTexture(bigUni);
            dev.destroyTexture(out1x1);
            dev.destroyTexture(outRef);
        }

        // N2: Odd-width halation pyramid (1999x128) preserves last-column (x=1998) specular highlight energy!
        {
            const uint32_t OW = 1999u, OH = 128u;
            std::vector<float> buf(static_cast<size_t>(OW) * OH * 4, 0.0f);
            for (size_t i = 0; i < static_cast<size_t>(OW) * OH; ++i) buf[i * 4 + 3] = 1.0f;
            for (uint32_t y = 40u; y < 88u; ++y) {
                size_t si = (static_cast<size_t>(y) * OW + (OW - 1u)) * 4u;
                buf[si + 0] = 60.0f; buf[si + 1] = 50.0f; buf[si + 2] = 40.0f;
            }
            auto scOdd = dev.createTexture({OW, OH, 1u, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                            TextureUsage::Sampled | TextureUsage::CopyDst, "N2OddHaloScene"});
            dev.uploadTexture2D(scOdd, {reinterpret_cast<const uint8_t*>(buf.data()), buf.size() * 4}, OW * 16);
            auto outOdd = dev.createTexture({OW, OH, 1u, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                             TextureUsage::RenderTarget | TextureUsage::CopySrc, "N2OddHaloOut"});
            UnifiedGraphConfig gn2{};
            gn2.simulate.stock_id = haloStock;
            gn2.simulate.enable_grain = false; gn2.simulate.enable_mtf = false;
            gn2.simulate.enable_dir = false; gn2.simulate.enable_halation = true;
            gn2.simulate.halation_return_ratio = 0.15f;
            gn2.medium = SessionMediumKind::TransmissionPrint;
            gn2.transmission_print.print_id = "vision2383";
            StillSession stN2(ctx);
            EXPECT_TRUE(stN2.render(scOdd, 0xA2000001ull, gn2, outOdd).ok, "N2: odd-width 1999x128 halation render ok");
            auto pxOdd = readbackRGBA8(dev, outOdd, OW, OH);
            double edgeGlow = 0.0;
            for (uint32_t y = 48u; y < 80u; ++y)
                for (uint32_t x = OW - 16u; x < OW - 2u; ++x)
                    edgeGlow += pxOdd[(static_cast<size_t>(y) * OW + x) * 4u + 0u];
            EXPECT_TRUE(edgeGlow > 1000.0, "N2: odd-width last column (x=1998) emits full halation glow (not dropped by floor/2)");
            dev.destroyTexture(scOdd);
            dev.destroyTexture(outOdd);
        }

        // N3: StillSession vs StreamSession outer-border parity with MTF + DIR + Hill gamma ALL active!
        {
            const std::string n3Stock = ctx.pack().resolveFilmStock("portra400").has_value() ? "portra400" : "vision500t";
            std::vector<float> pinBuf(static_cast<size_t>(W) * H * 4, 0.18f);
            for (size_t i = 0; i < static_cast<size_t>(W) * H; ++i) pinBuf[i * 4 + 3] = 1.0f;
            // Place sharp step & pinpoint right on outer border x=0 and interior x=64
            for (uint32_t y = 32u; y < 96u; ++y) {
                size_t b0 = (static_cast<size_t>(y) * W + 0u) * 4u;
                pinBuf[b0 + 0] = 3.5f; pinBuf[b0 + 1] = 2.0f; pinBuf[b0 + 2] = 0.8f;
                size_t bi = (static_cast<size_t>(y) * W + 64u) * 4u;
                pinBuf[bi + 0] = 0.02f; pinBuf[bi + 1] = 2.5f; pinBuf[bi + 2] = 0.5f;
            }
            auto pinTex = dev.createTexture({W, H, 1u, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                             TextureUsage::Sampled | TextureUsage::CopyDst, "N3BorderPin"});
            dev.uploadTexture2D(pinTex, {reinterpret_cast<const uint8_t*>(pinBuf.data()), pinBuf.size() * 4}, W * 16);

            UnifiedGraphConfig gn3{};
            gn3.simulate.stock_id = n3Stock;
            gn3.simulate.enable_grain = false; gn3.simulate.enable_halation = false;
            gn3.simulate.enable_mtf = true; gn3.simulate.enable_dir = true;
            gn3.medium = SessionMediumKind::DigitalOutput;
            StillSession stN3(ctx);
            EXPECT_TRUE(stN3.render(pinTex, 0xA3000001ull, gn3, outFull).ok, "N3: Still border MTF+DIR ok");
            auto pxSt = readbackRGBA8(dev, outFull, W, H);

            StreamConfig sn3{};
            sn3.simulate = gn3.simulate;
            sn3.medium = SessionMediumKind::DigitalOutput;
            sn3.enable_temporal_stats = false;
            StreamSession strN3(ctx);
            EXPECT_TRUE(strN3.prepare(W, H, PixelFormat::RGBA8Unorm, sn3), "N3: Stream border MTF+DIR prepare ok");
            EXPECT_TRUE(strN3.renderFrame(pinTex, sn3, outFull).ok, "N3: Stream border MTF+DIR frame ok");
            auto pxStr = readbackRGBA8(dev, outFull, W, H);
            strN3.releaseResources();

            uint32_t maxBorderD = 0, maxEdgeX0D = 0;
            for (size_t i = 0; i < pxSt.size(); ++i) {
                const uint32_t d = static_cast<uint32_t>(std::abs(int(pxSt[i]) - int(pxStr[i])));
                maxBorderD = std::max(maxBorderD, d);
                if (((i / 4u) % W) == 0u) maxEdgeX0D = std::max(maxEdgeX0D, d);
            }
            EXPECT_TRUE(maxEdgeX0D <= 1u && maxBorderD <= 2u,
                        "N3: Still vs Stream matches <= 1/255 at outer border x=0 and <= 2/255 full-frame with MTF+DIR+Hill active");
            dev.destroyTexture(pinTex);
        }
    }

    dev.destroyTexture(quadTex);
    dev.destroyTexture(outFull);
    dev.destroyTexture(outRoi);
    std::cout << "  [PASS] All Phase 3/4 blockers verified (Sibling isolation, Pinned Stream LUTs, Scan ROI, Mono, DigitalOutput, Ilfochrome, CustomLamp, Push+1, ROI-Sharpen, LensInf, Mid-stream reject, HDR Finishing)!\n";
}

void testAuditDefectRegressions(RenderContext& ctx, const std::string& packPath, const std::string& shaderDir) {
    std::cout << "--- Test 5B: Halation & Engine Defect Regression Suite (E1-E15, W2-W4, W14) ---\n";
    auto& dev = ctx.device();
    const uint32_t W = 128u, H = 64u;

    // Build a horizontal log-exposure grey ramp (0.01 .. 16.0 linear Rec.2020)
    std::vector<float> ramp(static_cast<size_t>(W) * H * 4u, 0.0f);
    for (uint32_t y = 0; y < H; ++y) {
        for (uint32_t x = 0; x < W; ++x) {
            float t = static_cast<float>(x) / static_cast<float>(W - 1u);
            float v = 0.01f * std::pow(1600.0f, t);
            size_t i = (static_cast<size_t>(y) * W + x) * 4u;
            ramp[i + 0] = v; ramp[i + 1] = v; ramp[i + 2] = v; ramp[i + 3] = 1.0f;
        }
    }
    auto rampTex = dev.createTexture({W, H, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                      TextureUsage::Sampled | TextureUsage::CopyDst, "RegRamp"});
    dev.uploadTexture2D(rampTex, {reinterpret_cast<const uint8_t*>(ramp.data()), ramp.size() * 4u}, W * 16u);
    auto outA = dev.createTexture({W, H, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                   TextureUsage::RenderTarget | TextureUsage::CopySrc, "RegOutA"});
    auto outB = dev.createTexture({W, H, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                   TextureUsage::RenderTarget | TextureUsage::CopySrc, "RegOutB"});

    // 1. Halation scaling (Audit §2): Vision3 500T remjet stays near 0.0008 (not 0.15), per-channel ratios preserved
    {
        auto v500 = ctx.pack().resolveFilmStock("vision500t");
        EXPECT_TRUE(v500.has_value(), "Reg-Halo: resolve vision500t");
        FilmSimulateParams sim{};
        sim.enable_halation = true;
        auto h500 = resolveEffectiveHalation(*v500, sim);
        EXPECT_TRUE(h500.weights_rgb[0] > 0.0004f && h500.weights_rgb[0] < 0.002f,
                    "Reg-Halo: Vision3 500T red halation weight reflects remjet (~0.0008, not 0.15)");
        EXPECT_TRUE(h500.weights_rgb[1] < h500.weights_rgb[0] * 0.25f,
                    "Reg-Halo: Vision3 500T green halation stays below 0.25x red");
        if (auto p400 = ctx.pack().resolveFilmStock("portra400"); p400.has_value()) {
            auto hp = resolveEffectiveHalation(*p400, sim);
            EXPECT_TRUE(hp.weights_rgb[0] > 0.003f && hp.weights_rgb[0] < 0.008f,
                        "Reg-Halo: Portra 400 red halation weight ~0.0055 (not 0.039)");
            EXPECT_TRUE(hp.weights_rgb[1] < 0.0003f && hp.weights_rgb[2] < 1e-5f,
                        "Reg-Halo: Portra 400 per-channel G/B ratios preserved");
        }
        sim.halation_return_ratio = 0.8f;
        sim.halation_scale = 2.0f;
        auto hHi = resolveEffectiveHalation(*v500, sim);
        EXPECT_TRUE(hHi.weights_rgb[0] > 0.55f && hHi.weights_rgb[0] <= 0.85f,
                    "Reg-Halo: halation_return_ratio override reaches > 0.55 without 0.50 cap");
    }

    // 2. E1: Print Correction on positive reversal slide (Provia 100F) must NOT pin R/B to Dmax!
    {
        UnifiedGraphConfig g0{};
        g0.simulate.stock_id = "provia100f";
        g0.simulate.enable_grain = false; g0.simulate.enable_halation = false;
        g0.medium = SessionMediumKind::DirectView;
        g0.simulate.print_correction = 0.0f;
        StillSession st(ctx);
        EXPECT_TRUE(st.render(rampTex, 0xE1000001ull, g0, outA).ok, "E1: Provia pc=0 render ok");
        auto px0 = readbackRGBA8(dev, outA, W, H);

        UnifiedGraphConfig g1 = g0;
        g1.simulate.print_correction = 0.001f;
        EXPECT_TRUE(st.render(rampTex, 0xE1000001ull, g1, outB).ok, "E1: Provia pc=0.001 render ok");
        auto px1 = readbackRGBA8(dev, outB, W, H);
        uint32_t maxD = 0;
        for (size_t i = 0; i < px0.size(); ++i)
            maxD = std::max<uint32_t>(maxD, static_cast<uint32_t>(std::abs(int(px0[i]) - int(px1[i]))));
        EXPECT_TRUE(maxD <= 3u, "E1: Provia print_correction=0.001 stays within <= 3/255 of pc=0 (not green/pinned)");
    }

    // 3. E2: Digital Reference styles on positive slide (Provia 100F) must NOT turn grade 0 into flat grey!
    {
        UnifiedGraphConfig g{};
        g.simulate.stock_id = "provia100f";
        g.simulate.enable_grain = false; g.simulate.enable_halation = false;
        g.medium = SessionMediumKind::DigitalOutput;
        g.digital_output.style = DigitalReferenceStyle::GradedPrint;
        g.digital_output.paper_grade = 0.0f;
        StillSession st(ctx);
        EXPECT_TRUE(st.render(rampTex, 0xE2000001ull, g, outA).ok, "E2: Provia DigitalOutput GradedPrint grade=0 ok");
        auto px = readbackRGBA8(dev, outA, W, H);
        uint8_t loG = px[(static_cast<size_t>(H / 2) * W + 4u) * 4u + 1u];
        uint8_t hiG = px[(static_cast<size_t>(H / 2) * W + (W - 5u)) * 4u + 1u];
        EXPECT_TRUE(int(hiG) - int(loG) > 80, "E2: Provia GradedPrint grade=0 retains tone separation (not flat grey)");

        // Positive AutoLevels shifts dark frame brightness upward
        auto darkTex = uploadUniformRGBA32F(dev, W, H, 0.04f, 0.04f, 0.04f, "E2DarkPos");
        g.digital_output.style = DigitalReferenceStyle::ReferenceExposure;
        g.digital_output.paper_grade = 2.0f;
        EXPECT_TRUE(st.render(darkTex, 0xE2000002ull, g, outA).ok, "E2: Provia RefExp dark ok");
        auto pxRef = readbackRGBA8(dev, outA, W, H);
        g.digital_output.style = DigitalReferenceStyle::AutoLevels;
        EXPECT_TRUE(st.render(darkTex, 0xE2000002ull, g, outB).ok, "E2: Provia AutoLevels dark ok");
        auto pxAuto = readbackRGBA8(dev, outB, W, H);
        size_t midIdx = (static_cast<size_t>(H / 2) * W + W / 2) * 4u + 1u;
        EXPECT_TRUE(pxAuto[midIdx] > pxRef[midIdx] + 15, "E2: Provia DigitalOutput AutoLevels lifts dark frame");
        dev.destroyTexture(darkTex);
    }

    // 4. E3: ra4_color_paper mid-grey anchor keeps highlight_detail=1 and print_preflash=0.10 sane!
    {
        auto midTex = uploadUniformRGBA32F(dev, W, H, 0.18f, 0.18f, 0.18f, "E3MidGrey");
        UnifiedGraphConfig g0{};
        g0.simulate.stock_id = "vision500t";
        g0.simulate.enable_grain = false; g0.simulate.enable_halation = false;
        g0.medium = SessionMediumKind::ReflectionPaperColor;
        g0.paper_color.paper_id = "ra4_color_paper";
        StillSession st(ctx);
        EXPECT_TRUE(st.render(midTex, 0xE3000001ull, g0, outA).ok, "E3: ra4_color_paper baseline ok");
        auto px0 = readbackRGBA8(dev, outA, W, H);

        UnifiedGraphConfig gHi = g0;
        gHi.paper_color.highlight_detail = 1.0f;
        EXPECT_TRUE(st.render(midTex, 0xE3000001ull, gHi, outB).ok, "E3: ra4_color_paper highlight_detail=1 ok");
        auto pxHi = readbackRGBA8(dev, outB, W, H);
        size_t mid = (static_cast<size_t>(H / 2) * W + W / 2) * 4u;
        int dMidHi = std::abs(int(px0[mid + 1]) - int(pxHi[mid + 1]));
        EXPECT_TRUE(dMidHi <= 4, "E3: ra4_color_paper highlight_detail=1 leaves mid-grey intact (not crushed to 30/18/14)");

        UnifiedGraphConfig gPre = g0;
        gPre.paper_color.preflash_linear_h = 0.10f;
        EXPECT_TRUE(st.render(midTex, 0xE3000001ull, gPre, outB).ok, "E3: ra4_color_paper preflash=0.10 ok");
        auto pxPre = readbackRGBA8(dev, outB, W, H);
        EXPECT_TRUE(pxPre[mid + 1] > 70, "E3: ra4_color_paper preflash=0.10 does not crush mid-grey to near-black");
        dev.destroyTexture(midTex);
    }

    // 5. E4: Continuous hdr_range at 0.998 vs 1.0 with 16x HDR headroom
    {
        UnifiedGraphConfig g0{};
        g0.simulate.stock_id = "vision500t";
        g0.simulate.enable_grain = false; g0.simulate.enable_halation = false;
        g0.simulate.hdr_headroom = 16.0f;
        g0.simulate.hdr_range = 1.0f;
        g0.medium = SessionMediumKind::DigitalOutput;
        StillSession st(ctx);
        EXPECT_TRUE(st.render(rampTex, 0xE4000001ull, g0, outA).ok, "E4: hdr_range=1.0 render ok");
        auto px10 = readbackRGBA8(dev, outA, W, H);

        UnifiedGraphConfig g998 = g0;
        g998.simulate.hdr_range = 0.998f;
        EXPECT_TRUE(st.render(rampTex, 0xE4000001ull, g998, outB).ok, "E4: hdr_range=0.998 render ok");
        auto px998 = readbackRGBA8(dev, outB, W, H);
        uint32_t maxD = 0;
        for (size_t i = 0; i < px10.size(); ++i)
            maxD = std::max<uint32_t>(maxD, static_cast<uint32_t>(std::abs(int(px10[i]) - int(px998[i]))));
        EXPECT_TRUE(maxD <= 2u, "E4: hdr_range is C1-continuous across 0.998 -> 1.0 (<= 2/255, not 82/255 jump)");
    }

    // 6. E5 + E6: Stream Auto Levels matches Still with enable_temporal_stats=false AND on push +2!
    {
        const std::string stId = ctx.pack().resolveFilmStock("portra400").has_value() ? "portra400" : "vision500t";
        UnifiedGraphConfig gSt{};
        gSt.simulate.stock_id = stId;
        gSt.simulate.push_pull_stops = 2.0f;
        gSt.simulate.exposure_ev = -1.2f;
        gSt.simulate.enable_grain = false; gSt.simulate.enable_halation = false;
        gSt.medium = SessionMediumKind::DigitalOutput;
        gSt.digital_output.style = DigitalReferenceStyle::AutoLevels;
        gSt.digital_output.paper_grade = 2.0f;
        StillSession still(ctx);
        EXPECT_TRUE(still.render(rampTex, 0xE5000001ull, gSt, outA).ok, "E5/E6: Still push+2 AutoLevels ok");
        auto pxSt = readbackRGBA8(dev, outA, W, H);

        StreamConfig sc{};
        sc.simulate = gSt.simulate;
        sc.medium = SessionMediumKind::DigitalOutput;
        sc.digital_output = gSt.digital_output;
        sc.enable_temporal_stats = false;
        StreamSession stream(ctx);
        EXPECT_TRUE(stream.prepare(W, H, PixelFormat::RGBA8Unorm, sc), "E5/E6: Stream push+2 AutoLevels prepare ok");
        auto rStr = stream.renderFrame(rampTex, sc, outB);
        EXPECT_TRUE(rStr.ok, "E5/E6: Stream push+2 AutoLevels render ok");
        auto pxStr = readbackRGBA8(dev, outB, W, H);
        stream.releaseResources();
        uint32_t maxD = 0;
        for (size_t i = 0; i < pxSt.size(); ++i)
            maxD = std::max<uint32_t>(maxD, static_cast<uint32_t>(std::abs(int(pxSt[i]) - int(pxStr[i]))));
        EXPECT_TRUE(maxD <= 2u, "E5/E6: Stream AutoLevels (temporal_stats=false, push+2) matches Still within <= 2/255");
    }

    // 7. E9: SpectralLUTCache never evicts brand-new entry when all older entries are pinned!
    {
        auto smallPack = AssetPackView::loadFile(packPath);
        auto smallDev  = createTestDevice(shaderDir);
        EXPECT_TRUE(smallPack.has_value() && smallDev != nullptr, "E9: small context setup");
        if (smallPack && smallDev) {
            SpectralLUTCache cache(*smallDev, 2u);
            EXPECT_TRUE(cache.initPipelines(false), "E9: cache initPipelines");
            auto s1 = smallPack->resolveFilmStock("vision500t");
            auto s2 = smallPack->resolveFilmStock("provia100f");
            auto s3 = smallPack->resolveFilmStock("hp5plus400");
            auto t1 = cache.getOrBuildExposureLUT(*s1, true);
            SpectralLUTCache::ScopedPin p1(cache, t1);
            auto t2 = cache.getOrBuildExposureLUT(*s2, true);
            SpectralLUTCache::ScopedPin p2(cache, t2);
            // Cache is now 2/2 pinned. Inserting t3 MUST NOT evict t3 itself!
            auto t3 = cache.getOrBuildExposureLUT(*s3, true);
            SpectralLUTCache::ScopedPin p3(cache, t3);
            EXPECT_TRUE(t3.valid() && smallDev->textureDesc(t3).width > 0u,
                        "E9: brand-new LUT texture remains valid (not evicted) when all prior entries are pinned");
        }
    }

    // 8. W3: StreamSession freeze_grain holds grain seed constant and renders bit-identical frames!
    {
        StreamConfig sc{};
        sc.simulate.stock_id = "vision500t";
        sc.simulate.enable_grain = true;
        sc.simulate.enable_halation = false;
        sc.medium = SessionMediumKind::DigitalOutput;
        sc.base_frame_seed = 4242u;
        sc.freeze_grain = true;
        sc.enable_temporal_stats = false;
        StreamSession stream(ctx);
        EXPECT_TRUE(stream.prepare(W, H, PixelFormat::RGBA8Unorm, sc), "W3: freeze_grain prepare ok");
        auto r0 = stream.renderFrame(rampTex, sc, outA);
        auto px0 = readbackRGBA8(dev, outA, W, H);
        auto r1 = stream.renderFrame(rampTex, sc, outB);
        auto px1 = readbackRGBA8(dev, outB, W, H);
        stream.releaseResources();
        EXPECT_TRUE(r0.ok && r1.ok && r0.effective_seed == 4242u && r1.effective_seed == 4242u && px0 == px1,
                    "W3: freeze_grain keeps effective_seed constant and produces bit-identical consecutive frames");
    }

    // 9. W14: Pre-emulsion scene_highlights/shadows/saturation/vibrance match Still vs Stream <= 1/255
    {
        UnifiedGraphConfig gSt{};
        gSt.simulate.stock_id = "vision500t";
        gSt.simulate.enable_grain = false; gSt.simulate.enable_halation = false;
        gSt.simulate.scene_highlights = -0.6f;
        gSt.simulate.scene_shadows = 0.5f;
        gSt.simulate.scene_saturation_offset = 0.25f;
        gSt.simulate.scene_vibrance = 0.35f;
        gSt.medium = SessionMediumKind::DigitalOutput;
        StillSession still(ctx);
        EXPECT_TRUE(still.render(rampTex, 0x14000001ull, gSt, outA).ok, "W14: Still pre-emulsion creative render ok");
        auto pxSt = readbackRGBA8(dev, outA, W, H);

        StreamConfig sc{};
        sc.simulate = gSt.simulate;
        sc.medium = SessionMediumKind::DigitalOutput;
        sc.enable_temporal_stats = false;
        StreamSession stream(ctx);
        EXPECT_TRUE(stream.prepare(W, H, PixelFormat::RGBA8Unorm, sc), "W14: Stream pre-emulsion prepare ok");
        EXPECT_TRUE(stream.renderFrame(rampTex, sc, outB).ok, "W14: Stream pre-emulsion render ok");
        auto pxStr = readbackRGBA8(dev, outB, W, H);
        stream.releaseResources();
        uint32_t maxD = 0;
        for (size_t i = 0; i < pxSt.size(); ++i)
            maxD = std::max<uint32_t>(maxD, static_cast<uint32_t>(std::abs(int(pxSt[i]) - int(pxStr[i]))));
        EXPECT_TRUE(maxD <= 1u, "W14: Pre-emulsion creative shaping matches Still vs Stream within <= 1/255");
    }

    dev.destroyTexture(rampTex);
    dev.destroyTexture(outA);
    dev.destroyTexture(outB);
    std::cout << "  [PASS] All audit defect regressions (Halation, E1-E9, W3, W14) verified!\n";
}

void testLiveScanSessionParityAndZeroAllocSoak300(RenderContext& ctx) {
    std::cout << "--- Test 5b: LiveScanSession Parity (Linear & sRGB RGBA8) + 300-Frame 1024x680 Zero-Alloc Soak ---\n";
    auto& dev = ctx.device();

    auto srgbEncode = [](float u) -> uint8_t {
        float c = std::clamp(u, 0.0f, 1.0f);
        float s = (c <= 0.0031308f) ? (12.92f * c) : (1.055f * std::pow(c, 1.0f / 2.4f) - 0.055f);
        return static_cast<uint8_t>(std::lround(std::clamp(s, 0.0f, 1.0f) * 255.0f));
    };
    auto srgbDecode = [](uint8_t b) -> float {
        float v = static_cast<float>(b) / 255.0f;
        return (v <= 0.04045f) ? (v / 12.92f) : std::pow((v + 0.055f) / 1.055f, 2.4f);
    };
    auto srgbToLinRec2020 = [&](uint8_t r8, uint8_t g8, uint8_t b8) -> std::array<float, 3> {
        float r = srgbDecode(r8), g = srgbDecode(g8), b = srgbDecode(b8);
        return {
            0.627403896f * r + 0.329283038f * g + 0.043313066f * b,
            0.069097289f * r + 0.919540395f * g + 0.011362316f * b,
            0.016391439f * r + 0.088013308f * g + 0.895595253f * b
        };
    };

    // Build synthetic masked orange color negative scan (sRGB 8-bit) with full tonal ramp + color patches
    auto makeSynthNegSrgb = [&](uint32_t w, uint32_t h) -> std::vector<uint8_t> {
        std::vector<uint8_t> buf(static_cast<size_t>(w) * h * 4, 255);
        // Clear film base (orange mask in linear sRGB: R~0.68, G~0.34, B~0.18)
        for (uint32_t y = 0; y < h; ++y) {
            float yf = static_cast<float>(y) / static_cast<float>(std::max(h - 1u, 1u));
            for (uint32_t x = 0; x < w; ++x) {
                float xf = static_cast<float>(x) / static_cast<float>(std::max(w - 1u, 1u));
                float dBase = 0.08f + 1.35f * xf;
                float dR = dBase + 0.25f * std::sin(yf * 6.28318f);
                float dG = dBase + 0.15f * std::cos(yf * 6.28318f);
                float dB = dBase - 0.20f * std::sin(yf * 6.28318f);
                float linR = 0.68f * std::pow(10.0f, -std::max(dR, 0.0f));
                float linG = 0.34f * std::pow(10.0f, -std::max(dG, 0.0f));
                float linB = 0.18f * std::pow(10.0f, -std::max(dB, 0.0f));
                size_t idx = (static_cast<size_t>(y) * w + x) * 4;
                buf[idx + 0] = srgbEncode(linR);
                buf[idx + 1] = srgbEncode(linG);
                buf[idx + 2] = srgbEncode(linB);
                buf[idx + 3] = 255;
            }
        }
        return buf;
    };

    const std::string stockId = ctx.pack().resolveFilmStock("portra400").has_value() ? "portra400" : "vision500t";
    auto baseRec2020 = srgbToLinRec2020(srgbEncode(0.68f), srgbEncode(0.34f), srgbEncode(0.18f));

    UnifiedGraphConfig cfg{};
    cfg.producer                        = ProducerKind::Scan;
    cfg.scanner.tier                    = ScannerCalibrationTier::Tier2_GuidedSetup;
    cfg.scanner.target_stock_id         = stockId;
    cfg.scanner.clear_base_rgb          = baseRec2020;
    cfg.scanner.stray_light_rgb         = {0.0f, 0.0f, 0.0f};
    cfg.scanner.color_separation        = 1.0f;
    cfg.scanner.use_sample_bounds       = true;
    cfg.scanner.min_sample_rgb          = {0.0005f, 0.0005f, 0.0005f};
    cfg.scanner.max_sample_rgb          = {baseRec2020[0] * 1.15f, baseRec2020[1] * 1.15f, baseRec2020[2] * 1.15f};
    cfg.scanner.opaque_density          = 4.0f;
    cfg.scanner.chroma_denoise          = 0.5f;
    cfg.medium                          = SessionMediumKind::DigitalOutput;
    cfg.digital_output.style            = DigitalReferenceStyle::AutoLevels;
    cfg.print_tone.mode                 = PrintToneMode::Global;
    cfg.display.gamut                   = DisplayGamut::DisplayP3;
    cfg.display.transfer                = DisplayTransfer::SRGB;
    cfg.display.delivery_intent         = DisplayDeliveryIntent::SDRBounded;
    cfg.display.dither_bits             = 0u;

    // 1. Parity vs StillSession at 256x170 (both linear RGBA32F input AND 8-bit sRGB RGBA8 GPU conversion!)
    {
        constexpr uint32_t W = 256, H = 170;
        auto srgbIn = makeSynthNegSrgb(W, H);
        std::vector<float> linRec2020(static_cast<size_t>(W) * H * 4, 1.0f);
        for (size_t i = 0; i < static_cast<size_t>(W) * H; ++i) {
            auto rgb = srgbToLinRec2020(srgbIn[i * 4 + 0], srgbIn[i * 4 + 1], srgbIn[i * 4 + 2]);
            linRec2020[i * 4 + 0] = rgb[0];
            linRec2020[i * 4 + 1] = rgb[1];
            linRec2020[i * 4 + 2] = rgb[2];
            linRec2020[i * 4 + 3] = 1.0f;
        }
        auto linTex = dev.createTexture({W, H, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                         TextureUsage::Sampled | TextureUsage::CopyDst, "LiveParityLinIn"});
        dev.uploadTexture2D(linTex, {reinterpret_cast<const uint8_t*>(linRec2020.data()), linRec2020.size() * 4}, W * 16);
        auto stillOut = dev.createTexture({W, H, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                           TextureUsage::RenderTarget | TextureUsage::CopySrc, "LiveParityStillOut"});

        StillSession still(ctx);
        auto rStill = still.render(linTex, 0x11FE0001ull, cfg, stillOut);
        EXPECT_TRUE(rStill.ok, "LiveScan parity reference StillSession::render ok");
        auto pxStill = readbackRGBA8(dev, stillOut, W, H);

        // 1a. LiveScanSession with linear RGBA32Float input
        LiveScanSession liveLin(ctx);
        EXPECT_TRUE(liveLin.prepare(W, H, PixelFormat::RGBA32Float, PixelFormat::RGBA8Unorm, cfg),
                    "LiveScanSession::prepare (RGBA32Float) ok");
        std::vector<uint8_t> pxLiveLin(static_cast<size_t>(W) * H * 4, 0);
        auto rLin = liveLin.renderHostFrame(
            std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(linRec2020.data()), linRec2020.size() * 4),
            W * 16, cfg, 1.0f, pxLiveLin, W * 4);
        uint32_t maxDiffLin = 0;
        for (size_t i = 0; i < pxStill.size(); ++i)
            maxDiffLin = std::max<uint32_t>(maxDiffLin, static_cast<uint32_t>(std::abs(int(pxStill[i]) - int(pxLiveLin[i]))));
        EXPECT_TRUE(rLin.ok && maxDiffLin <= 1u,
                    "LiveScanSession (linear RGBA32F) matches StillSession within <= 1/255");

        // 1b. LiveScanSession with 8-bit sRGB RGBA8Unorm input (GPU sRGB->linear Rec.2020)
        LiveScanSession liveSrgb(ctx);
        EXPECT_TRUE(liveSrgb.prepare(W, H, PixelFormat::RGBA8Unorm, PixelFormat::RGBA8Unorm, cfg),
                    "LiveScanSession::prepare (sRGB RGBA8Unorm) ok");
        std::vector<uint8_t> pxLiveSrgb(static_cast<size_t>(W) * H * 4, 0);
        auto rSrgb = liveSrgb.renderHostFrame(srgbIn, W * 4, cfg, 1.0f, pxLiveSrgb, W * 4);
        uint32_t maxDiffSrgb = 0;
        for (size_t i = 0; i < pxStill.size(); ++i)
            maxDiffSrgb = std::max<uint32_t>(maxDiffSrgb, static_cast<uint32_t>(std::abs(int(pxStill[i]) - int(pxLiveSrgb[i]))));
        EXPECT_TRUE(rSrgb.ok && maxDiffSrgb <= 1u,
                    "LiveScanSession (sRGB RGBA8Unorm GPU decode) matches StillSession within <= 1/255");
        std::cout << "  [PASS] LiveScanSession parity vs StillSession: linear maxDiff=" << maxDiffLin
                  << "/255, sRGB RGBA8 maxDiff=" << maxDiffSrgb << "/255\n";

        // 1c. Without print tone, Screen's red correction is for simulated film only: neither scan path has it.
        auto plain = cfg;
        plain.print_tone.mode      = PrintToneMode::Off;
        plain.digital_output.style = DigitalReferenceStyle::ReferenceExposure;
        auto rPlain = still.render(linTex, 0x11FE0001ull, plain, stillOut);
        pxStill = readbackRGBA8(dev, stillOut, W, H);
        LiveScanSession livePlain(ctx);
        EXPECT_TRUE(livePlain.prepare(W, H, PixelFormat::RGBA32Float, PixelFormat::RGBA8Unorm, plain),
                    "LiveScanSession::prepare (print tone off) ok");
        auto rLivePlain = livePlain.renderHostFrame(
            std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(linRec2020.data()), linRec2020.size() * 4),
            W * 16, plain, 1.0f, pxLiveLin, W * 4);
        uint32_t maxDiffPlain = 0;
        for (size_t i = 0; i < pxStill.size(); ++i)
            maxDiffPlain = std::max<uint32_t>(maxDiffPlain, static_cast<uint32_t>(std::abs(int(pxStill[i]) - int(pxLiveLin[i]))));
        std::cout << "  print tone off maxDiff=" << maxDiffPlain << "/255\n";
        EXPECT_TRUE(rPlain.ok && rLivePlain.ok && maxDiffPlain <= 1u,
                    "LiveScanSession matches StillSession with print tone off (no red correction on scans)");

        livePlain.releaseResources();
        liveLin.releaseResources();
        liveSrgb.releaseResources();
        dev.destroyTexture(linTex);
        dev.destroyTexture(stillOut);
    }

    // 2. 300-frame zero-alloc soak at 1024x680 + empty-backlight / opaque-holder gap hold + locked trim test
    {
        constexpr uint32_t W = 1024, H = 680;
        auto srgbIn = makeSynthNegSrgb(W, H);
        std::vector<uint8_t> bareBacklight(static_cast<size_t>(W) * H * 4, 255); // Pure white > max_sample_rgb
        std::vector<uint8_t> opaqueHolder(static_cast<size_t>(W) * H * 4, 0);    // Pure black < min_sample_rgb
        for (size_t i = 3; i < opaqueHolder.size(); i += 4) opaqueHolder[i] = 255;
        std::vector<uint8_t> outPx(static_cast<size_t>(W) * H * 4, 0);

        LiveScanSession live(ctx);
        EXPECT_TRUE(live.prepare(W, H, PixelFormat::RGBA8Unorm, PixelFormat::RGBA8Unorm, cfg),
                    "LiveScanSession::prepare(1024x680) ok");
        // Second identical prepare() MUST be an O(1) no-op
        EXPECT_TRUE(live.prepare(W, H, PixelFormat::RGBA8Unorm, PixelFormat::RGBA8Unorm, cfg),
                    "LiveScanSession::prepare repeat no-op ok");

        dev.resetPeakTextureBytes();
        const uint64_t steadyTexBytes  = dev.allocatedTextureBytes();
        const uint64_t steadyBufBytes  = dev.allocatedBufferBytes();
        const uint64_t steadyPeakBytes = dev.peakTextureBytes();
        const uint64_t steadyPoolAllocs = ctx.runtime().transientPoolAllocations();

        double sumGpuMs = 0.0;
        double maxSteadyGpuMs = 0.0;
        float evBeforeGap = 0.0f;
        float evAfterGap  = 0.0f;

        for (uint32_t i = 0; i < 300u; ++i) {
            const auto& frameIn = (i == 150u) ? bareBacklight : ((i == 151u) ? opaqueHolder : srgbIn);
            auto r = live.renderHostFrame(frameIn, W * 4, cfg, 0.12f, outPx, W * 4);
            EXPECT_TRUE(r.ok && r.frame_index == i, "LiveScanSession soak frame ok");
            if (i >= 1u) {
                sumGpuMs += r.gpu_ms;
                maxSteadyGpuMs = std::max(maxSteadyGpuMs, r.gpu_ms);
            }
            if (i == 149u) evBeforeGap = r.solved_exposure_ev;
            if (i == 152u) evAfterGap  = r.solved_exposure_ev;
        }

        EXPECT_TRUE(dev.allocatedTextureBytes() == steadyTexBytes,
                    "LiveScanSession: ZERO steady-state texture byte growth over 300 frames");
        EXPECT_TRUE(dev.allocatedBufferBytes() == steadyBufBytes,
                    "LiveScanSession: ZERO steady-state buffer byte growth over 300 frames");
        EXPECT_TRUE(dev.peakTextureBytes() == steadyPeakBytes,
                    "LiveScanSession: ZERO transient texture peak spikes over 300 frames");
        EXPECT_TRUE(ctx.runtime().transientPoolAllocations() == steadyPoolAllocs,
                    "LiveScanSession: ZERO TransientTexturePool allocs over 300 frames");
        EXPECT_TRUE(std::abs(evAfterGap - evBeforeGap) < 0.02f,
                    "LiveScanSession holds tone state across empty-backlight & opaque-holder gap frames");

        // Locked mode (ema_alpha = 0) + immediate user trim response
        auto rLock0 = live.renderHostFrame(srgbIn, W * 4, cfg, 0.0f, outPx, W * 4);
        const uint8_t midBefore = outPx[(static_cast<size_t>(H / 2) * W + W / 2) * 4 + 1];
        UnifiedGraphConfig cfgBright = cfg;
        cfgBright.print_tone.user_trim_ev = 1.0f;
        auto rLock1 = live.renderHostFrame(srgbIn, W * 4, cfgBright, 0.0f, outPx, W * 4);
        const uint8_t midAfter = outPx[(static_cast<size_t>(H / 2) * W + W / 2) * 4 + 1];
        EXPECT_TRUE(rLock0.ok && rLock1.ok && midAfter > midBefore + 10,
                    "LiveScanSession locked mode applies user_trim_ev immediately without re-metering");

        std::cout << "  [PASS] 300-frame 1024x680 zero-alloc soak: avg GPU="
                  << (sumGpuMs / 299.0) << " ms (max=" << maxSteadyGpuMs
                  << " ms) | gap EV delta=" << std::abs(evAfterGap - evBeforeGap) << " EV\n";
        live.releaseResources();
    }
}

void testScannedNegativeDenoiseRoiAllMedia(RenderContext& ctx) {
    std::cout << "--- Test 5c: Scanned Negative Denoise Sub-Frame ROI Across All Output Media ---\n";
    auto& dev = ctx.device();
    constexpr uint32_t W = 256, H = 192;
    constexpr RoiRect kRoi{40u, 32u, 160u, 120u};

    auto srgbToLinRec2020 = [](float r, float g, float b) -> std::array<float, 3> {
        return {
            0.6274039f * r + 0.3292830f * g + 0.0433131f * b,
            0.0690973f * r + 0.9195404f * g + 0.0113623f * b,
            0.0163914f * r + 0.0880133f * g + 0.8955953f * b
        };
    };

    std::vector<float> linRec2020(static_cast<size_t>(W) * H * 4u, 1.0f);
    for (uint32_t y = 0; y < H; ++y) {
        const float yf = static_cast<float>(y) / static_cast<float>(H - 1u);
        for (uint32_t x = 0; x < W; ++x) {
            const float xf = static_cast<float>(x) / static_cast<float>(W - 1u);
            const uint32_t h = (x * 73856093u) ^ (y * 19349663u);
            const float noise = (static_cast<float>(h & 1023u) / 1023.0f - 0.5f) * 0.08f;
            const float dBase = 0.12f + 1.25f * xf;
            const float dR = dBase + 0.20f * std::sin(yf * 6.28318f) + noise;
            const float dG = dBase + 0.12f * std::cos(yf * 6.28318f) - 0.5f * noise;
            const float dB = dBase - 0.18f * std::sin(yf * 6.28318f) + 0.7f * noise;
            const float linR = 0.68f * std::pow(10.0f, -std::max(dR, 0.0f));
            const float linG = 0.34f * std::pow(10.0f, -std::max(dG, 0.0f));
            const float linB = 0.18f * std::pow(10.0f, -std::max(dB, 0.0f));
            auto rgb = srgbToLinRec2020(linR, linG, linB);
            const size_t idx = (static_cast<size_t>(y) * W + x) * 4u;
            linRec2020[idx + 0] = rgb[0];
            linRec2020[idx + 1] = rgb[1];
            linRec2020[idx + 2] = rgb[2];
            linRec2020[idx + 3] = 1.0f;
        }
    }

    auto linTex = dev.createTexture({W, H, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                     TextureUsage::Sampled | TextureUsage::CopyDst, "ScanRoiDenoiseIn"});
    dev.uploadTexture2D(linTex, {reinterpret_cast<const uint8_t*>(linRec2020.data()), linRec2020.size() * 4u}, W * 16u);
    auto fullOut = dev.createTexture({W, H, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                      TextureUsage::RenderTarget | TextureUsage::CopySrc, "ScanRoiDenoiseFullOut"});
    auto roiOut  = dev.createTexture({kRoi.w, kRoi.h, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                      TextureUsage::RenderTarget | TextureUsage::CopySrc, "ScanRoiDenoiseRoiOut"});

    const std::string colorStock = ctx.pack().resolveFilmStock("gold200").has_value()
        ? "gold200"
        : (ctx.pack().resolveFilmStock("portra400").has_value() ? "portra400" : "vision500t");
    const auto baseRec2020 = srgbToLinRec2020(0.68f, 0.34f, 0.18f);

    UnifiedGraphConfig baseCfg{};
    baseCfg.producer                  = ProducerKind::Scan;
    baseCfg.scanner.tier              = ScannerCalibrationTier::Tier2_GuidedSetup;
    baseCfg.scanner.target_stock_id   = colorStock;
    baseCfg.scanner.clear_base_rgb    = baseRec2020;
    baseCfg.scanner.stray_light_rgb   = {0.0f, 0.0f, 0.0f};
    baseCfg.scanner.color_separation  = 1.0f;
    baseCfg.scanner.use_sample_bounds = true;
    baseCfg.scanner.min_sample_rgb    = {0.0005f, 0.0005f, 0.0005f};
    baseCfg.scanner.max_sample_rgb    = {baseRec2020[0] * 1.15f, baseRec2020[1] * 1.15f, baseRec2020[2] * 1.15f};
    baseCfg.scanner.opaque_density    = 4.0f;
    baseCfg.scanner.chroma_denoise    = 0.5f;
    baseCfg.scanner.luma_denoise      = 0.3f;
    baseCfg.display.gamut             = DisplayGamut::DisplayP3;
    baseCfg.display.transfer          = DisplayTransfer::SRGB;
    baseCfg.display.delivery_intent   = DisplayDeliveryIntent::SDRBounded;
    baseCfg.display.dither_bits       = 0u;

    StillSession still(ctx);
    auto verifyMedium = [&](const char* label, const UnifiedGraphConfig& cfg, bool checkParity) {
        auto rFull = still.render(linTex, 0x5CA90001ull, cfg, fullOut);
        EXPECT_TRUE(rFull.ok, std::string("Scan denoise full-frame ok: ") + label + " (" + rFull.error + ")");
        auto rRoi = still.render(linTex, 0x5CA90001ull, cfg, roiOut, kRoi);
        EXPECT_TRUE(rRoi.ok, std::string("Scan denoise sub-frame ROI ok: ") + label + " (" + rRoi.error + ")");
        if (checkParity && rFull.ok && rRoi.ok) {
            auto pxFull = readbackRGBA8(dev, fullOut, W, H);
            auto pxRoi  = readbackRGBA8(dev, roiOut, kRoi.w, kRoi.h);
            uint32_t maxDiff = 0u;
            for (uint32_t y = 0; y < kRoi.h; ++y) {
                for (uint32_t x = 0; x < kRoi.w; ++x) {
                    const size_t fi = (static_cast<size_t>(kRoi.y + y) * W + (kRoi.x + x)) * 4u;
                    const size_t ri = (static_cast<size_t>(y) * kRoi.w + x) * 4u;
                    for (int c = 0; c < 3; ++c) {
                        maxDiff = std::max<uint32_t>(maxDiff, static_cast<uint32_t>(std::abs(int(pxFull[fi + c]) - int(pxRoi[ri + c]))));
                    }
                }
            }
            EXPECT_TRUE(maxDiff <= 1u, std::string("Scan denoise ROI matches full-frame crop <= 1/255: ") + label +
                        " (maxDiff=" + std::to_string(maxDiff) + ")");
        }
    };

    // 1. DigitalOutput (AutoLevels + PrintTone)
    {
        auto c = baseCfg;
        c.medium               = SessionMediumKind::DigitalOutput;
        c.digital_output.style = DigitalReferenceStyle::AutoLevels;
        c.print_tone.mode      = PrintToneMode::Global;
        verifyMedium("DigitalOutput(AutoLevels)", c, true);
        // Verify subsequent slider drag on same ROI hits developed cache cleanly with 0 apron mismatch
        c.print_tone.user_trim_ev = 0.25f;
        auto rHit = still.render(linTex, 0x5CA90001ull, c, roiOut, kRoi);
        EXPECT_TRUE(rHit.ok && rHit.developed_cache_hit, "Scan denoise ROI follow-up drag hits developed cache");
        // Toggle OutputEffects ON then OFF on same ROI
        c.output_effects.sharpen_amount   = 0.4f;
        c.output_effects.sharpen_sigma_px = 1.5f;
        verifyMedium("DigitalOutput(AutoLevels+Effects)", c, true);
        c.output_effects = {};
        verifyMedium("DigitalOutput(AutoLevels-NoEffectsAgain)", c, true);
    }

    // 2. DigitalOutput CineonLog (including with output_effects set, where deliverRegion disables effects)
    {
        auto c = baseCfg;
        c.medium               = SessionMediumKind::DigitalOutput;
        c.digital_output.style = DigitalReferenceStyle::CineonLog;
        c.display.transfer     = DisplayTransfer::Linear;
        c.output_effects.sharpen_amount = 0.5f;
        verifyMedium("DigitalOutput(CineonLog+EffectsIgnored)", c, true);
    }

    // 3. DirectView
    {
        auto c = baseCfg;
        c.medium = SessionMediumKind::DirectView;
        verifyMedium("DirectView", c, true);
    }

    // 4. ReflectionPaperColor
    if (ctx.pack().resolveReflectionPaper("ektacolor-edge").has_value()) {
        auto c = baseCfg;
        c.medium             = SessionMediumKind::ReflectionPaperColor;
        c.paper_color.paper_id = "ektacolor-edge";
        c.print_tone.mode    = PrintToneMode::Global;
        verifyMedium("ReflectionPaperColor(ektacolor-edge)", c, true);
    }

    // 5. TransmissionPrint
    if (ctx.pack().resolveTransmissionPrint("vision2383").has_value()) {
        auto c = baseCfg;
        c.medium                      = SessionMediumKind::TransmissionPrint;
        c.transmission_print.print_id = "vision2383";
        c.print_tone.mode             = PrintToneMode::Global;
        verifyMedium("TransmissionPrint(vision2383)", c, true);
    }

    // 6. LabScan & Telecine
    {
        auto c = baseCfg;
        c.medium = SessionMediumKind::LabScan;
        verifyMedium("LabScan", c, true);
        c.medium = SessionMediumKind::Telecine;
        verifyMedium("Telecine", c, true);
    }

    // 7. Monochrome ReflectionPaperVC
    const std::string monoStock = ctx.pack().resolveFilmStock("trix400").has_value()
        ? "trix400"
        : (ctx.pack().resolveFilmStock("hp5").has_value() ? "hp5" : "");
    if (!monoStock.empty() && ctx.pack().resolveReflectionPaper("vc_bw_multigrade").has_value()) {
        auto c = baseCfg;
        c.scanner.target_stock_id = monoStock;
        c.scanner.chroma_denoise  = 0.0f;
        c.scanner.luma_denoise    = 0.5f;
        c.medium                  = SessionMediumKind::ReflectionPaperVC;
        c.paper_vc.paper_id       = "vc_bw_multigrade";
        verifyMedium("ReflectionPaperVC(vc_bw_multigrade)", c, true);
    }

    dev.destroyTexture(linTex);
    dev.destroyTexture(fullOut);
    dev.destroyTexture(roiOut);
    std::cout << "  [PASS] Scanned negative denoise ROI delivery verified across all media (zero seams!)\n";
}

} // namespace

// Screen's red correction: only reds move; neutrals and other hues stay exact.
void testScreenRedHold(RenderContext& ctx) {
    std::cout << "--- Test: Screen red hold ---\n";
    const auto& on = kScreenRedHoldNegative;
    using Read = std::array<float, 3>;
    for (const Read& r : {Read{0.0f, 0.0f, 0.0f}, Read{0.7f, 0.7f, 0.7f}, Read{-0.5f, -0.5f, -0.5f}, // neutrals
                          Read{0.4f, -0.1f, 0.3f}, Read{0.4f, 0.2f, -0.2f}, Read{0.3f, -0.1f, -0.1f}, // green, blue, cyan
                          Read{-0.2f, -0.2f, 0.4f}, Read{-0.1f, 0.4f, -0.1f}}) {                      // yellow, magenta
        EXPECT_TRUE(holdScreenReds(r, on) == r, "red hold leaves neutrals and other hues exactly as read");
    }
    const Read red{-0.3f, 0.3f, 0.35f};
    const Read held = holdScreenReds(red, on);
    EXPECT_TRUE(held[0] > red[0] && held[1] < red[1] && held[2] < red[2], "red hold draws a red's records together");
    EXPECT_TRUE(held[0] < held[1] && held[0] < held[2], "a red stays a red");
    EXPECT_TRUE(holdScreenReds(red, kScreenRedHoldOff) == red, "red hold off is the identity");
    const Read faint = holdScreenReds({-0.005f, 0.0f, 0.0f}, on);
    EXPECT_TRUE(std::abs(faint[1]) < 2e-4f && std::abs(faint[2]) < 2e-4f, "near-neutrals barely move");

    // End to end through the GPU table.
    auto& dev = ctx.device();
    constexpr uint32_t N = 32;
    auto redTex = uploadUniformRGBA32F(dev, N, N, 0.18f, 0.045f, 0.03f, "RedHoldPatch");
    auto out = dev.createTexture({N, N, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                  TextureUsage::RenderTarget | TextureUsage::CopySrc, "RedHoldOut"});
    UnifiedGraphConfig g{};
    g.simulate.stock_id = "portra400";
    g.simulate.enable_grain = false; g.simulate.enable_halation = false;
    g.medium = SessionMediumKind::DigitalOutput;
    g.digital_output.style = DigitalReferenceStyle::ReferenceExposure;
    StillSession st(ctx);
    EXPECT_TRUE(st.render(redTex, 0x2ED00001ull, g, out).ok, "red patch renders");
    const auto a = readbackRGBA8(dev, out, N, N);
    const size_t mid = (static_cast<size_t>(N / 2) * N + N / 2) * 4u;
    std::cout << "  red patch: " << int(a[mid]) << " " << int(a[mid + 1]) << " " << int(a[mid + 2]) << "\n";
    EXPECT_TRUE(a[mid] > a[mid + 1] + 40 && a[mid] > a[mid + 2] + 40, "red patch is still plainly red");
    dev.destroyTexture(redTex);
    dev.destroyTexture(out);
}

int main(int argc, char** argv) {
    if (argc < 3) {
        std::cerr << "Usage: test_phase3_sessions_and_capi <pack.ffpack> <compiled_metal_shader_dir>\n";
        return 2;
    }

    auto pack = AssetPackView::loadFile(argv[1]);
    if (!pack) {
        std::cerr << "Failed to load AssetPack: " << argv[1] << "\n";
        return 2;
    }
    auto dev = createTestDevice(argv[2]);
    if (!dev) {
        std::cerr << "Failed to create Metal device\n";
        return 2;
    }

    RenderContext ctx(std::move(dev), std::move(*pack));
    EXPECT_TRUE(ctx.prewarmAllPipelines(false), "RenderContext::prewarmAllPipelines succeeded");

    testFilmLensPreGate(ctx);
    testFilmFinishing(ctx);
    testScreenRedHold(ctx);
    testStillSessionProxyInvariance(ctx);
    testRollSessionConsistency(ctx);
    testStreamSessionZeroAllocSoak120(ctx);
    testLiveScanSessionParityAndZeroAllocSoak300(ctx);
    testScannedNegativeDenoiseRoiAllMedia(ctx);
    testStillRowPassesMatchWholeFrame(ctx);
    testFrameWindowPrintsAsPartOfWholeFrame(ctx);
    testPhase34AuditBlockers(ctx);
    testStreamMeterWithMediumMtf(ctx);
    testAuditDefectRegressions(ctx, argv[1], argv[2]);

    std::cout << "--- Test 6: Pure C99 FilmCAPI Lifecycle (mmap mount, host transfer, Still + Stream) ---\n";
    int c99rc = run_pure_c99_capi_test(argv[1], argv[2]);
    EXPECT_TRUE(c99rc == 0, "Pure C99 FilmCAPI smoke test passed");
    if (c99rc == 0) {
        std::cout << "  [PASS] Pure C99 FilmCAPI (mmap, Lens+2383+Finishing StillSession, StreamSession) passed!\n";
    }

    if (g_failures == 0) {
        std::cout << "\n[PHASE 3 RESULT] ALL SESSIONS, LENS, FINISHING & C99 CAPI TESTS PASSED (0 failures).\n";
        return 0;
    }
    std::cerr << "\n[PHASE 3 RESULT] FAILED with " << g_failures << " failure(s).\n";
    return 1;
}
