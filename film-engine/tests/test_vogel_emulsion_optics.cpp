// Vogel Emulsion Turbidity, Multi-Component Halation, Output-Medium Optical MTF & Optional 35mm FilmLens Suite.
// Verifies:
//   1. Frieser 2-tier emulsion turbidity melts +5 EV / +8 EV highlights across R/G/B (R > G > B, 0 negative DIR trench)
//   2. Unfitted consumer stocks (gold200) no longer exceed 100% MTF at 20-50 cy/mm
//   3. Multi-component halation (0.035 mm near + 0.14 mm base) + halationReturnMatrix on cinestill800t
//   4. Output-medium optical MTF across LabScan / RA-4 / TransmissionPrint / CineonLog (0/255 uniform invariance,
//      0/255 ROI parity, <= 2/255 Still/Stream parity)
//   5. Optional 35mm FilmLens taking-lens MTF + local highlight glare (off by default, uniform-field invariant,
//      C ABI preset & override support)

#include "test_gpu.hpp"

#include "film/assets/pack_loader.hpp"
#include "film/capi/film_capi.h"
#include "film/compute/backend.hpp"
#include "film/lens/film_lens.hpp"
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
using namespace film::graph;
using namespace film::lens;
using namespace film::session;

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

std::vector<uint8_t> readbackRGBA8(IGpuDevice& dev, GpuTextureHandle tex, uint32_t w, uint32_t h) {
    std::vector<uint8_t> out(static_cast<size_t>(w) * h * 4u, 0u);
    dev.readbackTexture2D(tex, out, w * 4u);
    return out;
}

std::vector<float> readbackRGBA32F(IGpuDevice& dev, GpuTextureHandle tex, uint32_t w, uint32_t h) {
    std::vector<float> out(static_cast<size_t>(w) * h * 4u, 0.0f);
    dev.readbackTexture2D(
        tex,
        std::span<uint8_t>(reinterpret_cast<uint8_t*>(out.data()), out.size() * sizeof(float)),
        w * 16u);
    return out;
}

GpuTextureHandle uploadSceneRGBA32F(IGpuDevice& dev, uint32_t w, uint32_t h,
                                    const std::vector<float>& rgba, const char* label) {
    auto tex = dev.createTexture({w, h, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                  TextureUsage::Sampled | TextureUsage::CopyDst, label});
    dev.uploadTexture2D(
        tex,
        std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(rgba.data()), rgba.size() * sizeof(float)),
        w * 16u);
    return tex;
}

// Compute 1D MTF from a vertical step edge ESF (averaged over center rows) at frequency f_cy_mm (given px_per_mm).
double computeEdgeMtfAtFreq(const std::vector<double>& esf, double px_per_mm, double f_cy_mm) {
    if (esf.size() < 32) return 0.0;
    const size_t n = esf.size();
    std::vector<double> lsf(n - 1, 0.0);
    double dc = 0.0;
    for (size_t i = 0; i + 1 < n; ++i) {
        lsf[i] = esf[i + 1] - esf[i];
        dc += lsf[i];
    }
    if (std::abs(dc) < 1e-9) return 0.0;
    const double omega = 2.0 * 3.14159265358979323846 * (f_cy_mm / px_per_mm);
    double re = 0.0, im = 0.0;
    for (size_t i = 0; i < lsf.size(); ++i) {
        const double ang = omega * static_cast<double>(i);
        re += lsf[i] * std::cos(ang);
        im -= lsf[i] * std::sin(ang);
    }
    return std::hypot(re, im) / std::abs(dc);
}

// Measure 10-90% visual edge width in pixels on a monotonic (or near-monotonic) rising edge profile.
double measureEdgeWidth1090Px(const std::vector<double>& prof) {
    if (prof.size() < 32) return 0.0;
    const double lo = prof[4];
    const double hi = prof[prof.size() - 5];
    const double span = hi - lo;
    if (span <= 1e-6) return 0.0;
    const double t10 = lo + 0.10 * span;
    const double t90 = lo + 0.90 * span;
    double x10 = -1.0, x90 = -1.0;
    for (size_t i = 1; i < prof.size(); ++i) {
        if (x10 < 0.0 && prof[i] >= t10) {
            const double d = std::max(prof[i] - prof[i - 1], 1e-9);
            x10 = static_cast<double>(i - 1) + std::clamp((t10 - prof[i - 1]) / d, 0.0, 1.0);
        }
        if (x90 < 0.0 && prof[i] >= t90) {
            const double d = std::max(prof[i] - prof[i - 1], 1e-9);
            x90 = static_cast<double>(i - 1) + std::clamp((t90 - prof[i - 1]) / d, 0.0, 1.0);
        }
    }
    return (x10 >= 0.0 && x90 >= x10) ? (x90 - x10) : 0.0;
}

} // namespace

int main(int argc, char** argv) {
    if (argc < 3) {
        std::cerr << "Usage: " << argv[0] << " <full_catalog.ffpack> <metal_shader_dir>\n";
        return 2;
    }

    auto pack = AssetPackView::loadFile(argv[1]);
    EXPECT_TRUE(pack.has_value(), "load full_catalog.ffpack");
    if (!pack) return 1;

    auto devPtr = createTestDevice(argv[2]);
    EXPECT_TRUE(devPtr != nullptr, "create Metal GPU device");
    if (!devPtr) return 1;

    RenderContext ctx(std::move(devPtr), std::move(*pack));
    EXPECT_TRUE(ctx.prewarmAllPipelines(false), "prewarm all Vogel pipelines");
    auto& dev = ctx.device();

    // =========================================================================
    // Test 1: Emulsion Turbidity & +5/+8 EV Highlight Melt (gold200 & portra400)
    // =========================================================================
    std::cout << "--- Test 1: Emulsion Turbidity & Highlight Melt (+5 EV / +8 EV, 100 px/mm) ---\n";
    {
        // 3600x128 @ 36 mm gate -> exact 100 px/mm (10 um/px)!
        constexpr uint32_t W = 3600u, H = 128u;
        constexpr uint32_t kEdgeX = W / 2u;

        auto makeStepScene = [&](float leftVal, float rightVal, const char* label) {
            std::vector<float> pix(static_cast<size_t>(W) * H * 4u, 1.0f);
            for (uint32_t y = 0; y < H; ++y) {
                for (uint32_t x = 0; x < W; ++x) {
                    const float v = (x < kEdgeX) ? leftVal : rightVal;
                    const size_t o = (static_cast<size_t>(y) * W + x) * 4u;
                    pix[o + 0] = v;
                    pix[o + 1] = v;
                    pix[o + 2] = v;
                    pix[o + 3] = 1.0f;
                }
            }
            return uploadSceneRGBA32F(dev, W, H, pix, label);
        };

        auto sceneMid  = makeStepScene(0.10f, 0.36f, "OpticsMidStep");
        auto scene5Ev  = makeStepScene(0.02f, 5.76f, "Optics5EvStep");   // +5 EV over 0.18
        auto scene8Ev  = makeStepScene(0.02f, 46.08f, "Optics8EvStep");  // +8 EV over 0.18
        auto outTex    = dev.createTexture({W, H, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                            TextureUsage::RenderTarget | TextureUsage::CopySrc, "OpticsOut"});

        StillSession still(ctx);
        for (const std::string& stockId : {std::string("gold200"), std::string("portra400")}) {
            UnifiedGraphConfig cfg{};
            cfg.simulate.stock_id       = stockId;
            cfg.simulate.gate_width_mm  = 36.0f;
            cfg.simulate.gate_height_mm = 1.28f; // Exact isotropic 100 px/mm (10 um/px) on 3600x128 strip!
            cfg.simulate.enable_mtf     = true;
            cfg.simulate.enable_halation = true;
            cfg.simulate.enable_dir    = true;
            cfg.simulate.enable_grain  = false;
            cfg.medium                 = SessionMediumKind::DigitalOutput; // 0 medium MTF -> pure film emulsion!
            cfg.display.gamut          = DisplayGamut::SRGB;
            cfg.display.transfer       = DisplayTransfer::SRGB;

            // Midtone MTF check (100 px/mm)
            auto rMid = still.render(sceneMid, 0xA001ull + stockId.size(), cfg, outTex);
            EXPECT_TRUE(rMid.ok, "render midtone step");
            auto pxMid = readbackRGBA8(dev, outTex, W, H);
            std::vector<double> esfG(128, 0.0);
            for (size_t i = 0; i < 128; ++i) {
                const uint32_t x = kEdgeX - 64u + static_cast<uint32_t>(i);
                double sum = 0.0;
                for (uint32_t y = 32; y < 96; ++y) {
                    sum += static_cast<double>(pxMid[(static_cast<size_t>(y) * W + x) * 4u + 1u]) / 255.0;
                }
                esfG[i] = sum / 64.0;
            }
            const double mtf20 = computeEdgeMtfAtFreq(esfG, 100.0, 20.0);
            const double mtf50 = computeEdgeMtfAtFreq(esfG, 100.0, 50.0);
            std::printf("  [%s pure emulsion] midtone MTF(G): 20 cy/mm = %.1f%%, 50 cy/mm = %.1f%%\n",
                        stockId.c_str(), mtf20 * 100.0, mtf50 * 100.0);
            if (stockId == "gold200") {
                EXPECT_TRUE(mtf20 < 0.98, "gold200 midtone MTF @ 20 cy/mm no longer exceeds 100%");
                EXPECT_TRUE(mtf50 < 0.65, "gold200 midtone MTF @ 50 cy/mm rolls off below 65%");
            }

            // +5 EV and +8 EV highlight melt checks
            auto evalBleed = [&](GpuTextureHandle scTex, uint64_t hash, int offsetPx) -> std::array<double, 3> {
                auto rr = still.render(scTex, hash, cfg, outTex);
                EXPECT_TRUE(rr.ok, "render highlight step");
                auto px = readbackRGBA8(dev, outTex, W, H);
                std::array<double, 3> farDark{0.0, 0.0, 0.0};
                std::array<double, 3> atOff{0.0, 0.0, 0.0};
                const uint32_t xFar = 64u;
                const uint32_t xOff = static_cast<uint32_t>(static_cast<int>(kEdgeX) + offsetPx);
                for (uint32_t y = 32; y < 96; ++y) {
                    for (int c = 0; c < 3; ++c) {
                        farDark[c] += static_cast<double>(px[(static_cast<size_t>(y) * W + xFar) * 4u + c]) / 255.0;
                        atOff[c]   += static_cast<double>(px[(static_cast<size_t>(y) * W + xOff) * 4u + c]) / 255.0;
                    }
                }
                return {(atOff[0] - farDark[0]) / 64.0, (atOff[1] - farDark[1]) / 64.0, (atOff[2] - farDark[2]) / 64.0};
            };

            const auto b5_20um = evalBleed(scene5Ev, 0xB001ull + stockId.size(), -2); // -20 um
            const auto b5_50um = evalBleed(scene5Ev, 0xB001ull + stockId.size(), -5); // -50 um
            const auto b8_50um = evalBleed(scene8Ev, 0xC001ull + stockId.size(), -5); // -50 um
            std::printf("  [%s highlight melt] +5EV @ -20um RGB=(%+.3f,%+.3f,%+.3f) | +5EV @ -50um=(%+.3f,%+.3f,%+.3f) | +8EV @ -50um=(%+.3f,%+.3f,%+.3f)\n",
                        stockId.c_str(),
                        b5_20um[0], b5_20um[1], b5_20um[2],
                        b5_50um[0], b5_50um[1], b5_50um[2],
                        b8_50um[0], b8_50um[1], b8_50um[2]);

            // Zero negative DIR dark trench on highlights, positive bleed across R, G, B, and depth-ordered R > G > B!
            EXPECT_TRUE(b5_20um[0] > 0.08 && b5_20um[1] > 0.04 && b5_20um[2] > 0.01,
                        "+5 EV highlight melts positively across R, G, B at -20 um (0 negative DIR dark outline)");
            EXPECT_TRUE(b5_20um[0] > b5_20um[1] && b5_20um[0] > b5_20um[2],
                        "+5 EV highlight turbidity at -20 um is widest in deepest Red layer");
            EXPECT_TRUE(b8_50um[0] > b8_50um[1] && b8_50um[1] > b8_50um[2] && b8_50um[2] > 0.02,
                        "+8 EV wide turbidity at -50 um obeys physical layer-depth ordering R > G > B");
            EXPECT_TRUE(b8_50um[0] > b5_50um[0] && b8_50um[1] > b5_50um[1] && b8_50um[2] > b5_50um[2],
                        "+8 EV melts deeper into emulsion than +5 EV across all 3 layers");
        }

        dev.destroyTexture(sceneMid);
        dev.destroyTexture(scene5Ev);
        dev.destroyTexture(scene8Ev);
        dev.destroyTexture(outTex);
    }

    // =========================================================================
    // Test 2: Multi-Component Halation + Return Matrix on cinestill800t
    // =========================================================================
    std::cout << "--- Test 2: Multi-Component Halation & Return Matrix (cinestill800t) ---\n";
    {
        auto cs800 = ctx.pack().resolveFilmStock("cinestill800t");
        EXPECT_TRUE(cs800.has_value(), "resolve cinestill800t");
        if (cs800) {
            FilmSimulateParams sim{};
            sim.stock_id = "cinestill800t";
            const auto sc = resolveOpticalScatter(*cs800, sim);
            std::printf("  [cinestill800t solved] near=%.3fmm (r_ring=%.3f sig_ring=%.3f) tail=%.3fmm wR=%.4f nearShare=%.3f\n",
                        sc.halo.near_halo_mm, sc.halo.r_ring_mm[0], sc.halo.sigma_ring_mm[0],
                        sc.halo.base_halo_mm, sc.halo.weights_rgb[0], sc.halo.near_share);
            EXPECT_TRUE(sc.active_halo_near && sc.active_halo_base && sc.halo.ring_active && sc.halo.use_spectral_halo_lut,
                        "cinestill800t activates physical TIR ring + multi-bounce tail & 81-band spectral halation launch by default");
            EXPECT_TRUE(sc.halo.near_halo_mm >= 0.25f && sc.halo.base_halo_mm >= 0.50f &&
                            sc.halo.weights_rgb[0] > 0.15f && sc.halo.near_share >= 0.5f,
                        "cinestill800t derives physical TIR caustic ring (~0.33 mm), multi-bounce tail (~0.54 mm), and return strength");

            if (auto v500 = ctx.pack().resolveFilmStock("vision500t"); v500) {
                FilmSimulateParams vSim{};
                vSim.stock_id = "vision500t";
                const auto scV = resolveOpticalScatter(*v500, vSim);
                EXPECT_TRUE(!scV.active_halo_near && scV.active_halo_base && scV.halo.weights_rgb[0] < 0.002f,
                            "vision500t stays single-lobe remjet-backed without extra near-halo pass");
            }

            // Slider regression guards: halation_scale > 3x, halation_haze_mm widens in quadrature, anti_halation_scale > 2x.
            {
                FilmSimulateParams s3{}, s10{};
                s3.stock_id = "portra400"; s3.halation_scale = 3.0f;
                s10.stock_id = "portra400"; s10.halation_scale = 10.0f;
                if (auto p400 = ctx.pack().resolveFilmStock("portra400"); p400) {
                    const auto h3 = resolveEffectiveHalation(*p400, s3);
                    const auto h10 = resolveEffectiveHalation(*p400, s10);
                    EXPECT_TRUE(h10.weights_rgb[0] > h3.weights_rgb[0] * 2.5f,
                                "halation_scale continues increasing past 3x across the +6-stop slider range");
                }
                FilmSimulateParams hBase{}, hHaze{};
                hBase.stock_id = "cinestill800t";
                hHaze.stock_id = "cinestill800t";
                hHaze.halation_haze_mm = 0.10f; // 100 um Base Haze max
                const auto rBase = resolveEffectiveHalation(*cs800, hBase);
                const auto rHaze = resolveEffectiveHalation(*cs800, hHaze);
                EXPECT_TRUE(rHaze.near_halo_mm > rBase.near_halo_mm && rHaze.base_halo_mm > rBase.base_halo_mm,
                            "halation_haze_mm widens both halo lobes in quadrature rather than shrinking them");
                FilmSimulateParams ah2{}, ah4{};
                ah2.stock_id = "cinestill800t"; ah2.anti_halation_scale = 2.0f;
                ah4.stock_id = "cinestill800t"; ah4.anti_halation_scale = 4.0f;
                const auto rAh2 = resolveEffectiveHalation(*cs800, ah2);
                const auto rAh4 = resolveEffectiveHalation(*cs800, ah4);
                EXPECT_TRUE(rAh4.weights_rgb[0] < rAh2.weights_rgb[0] * 0.5f,
                            "anti_halation_scale continues attenuating above 2.0 up to 4.0");
            }

            constexpr uint32_t W = 1024u, H = 128u;
            std::vector<float> pix(static_cast<size_t>(W) * H * 4u, 0.01f);
            for (uint32_t y = 0; y < H; ++y) {
                for (uint32_t x = 0; x < W; ++x) {
                    const size_t o = (static_cast<size_t>(y) * W + x) * 4u;
                    pix[o + 3] = 1.0f;
                    // Intense narrow red-dominant specular bar (width 20 px)
                    if (x >= W / 2u - 10u && x <= W / 2u + 10u) {
                        pix[o + 0] = 32.0f;
                        pix[o + 1] = 8.0f;
                        pix[o + 2] = 2.0f;
                    }
                }
            }
            auto sceneTex = uploadSceneRGBA32F(dev, W, H, pix, "Cs800HaloScene");
            auto outOn  = dev.createTexture({W, H, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                             TextureUsage::RenderTarget | TextureUsage::CopySrc, "Cs800HaloOn"});
            auto outOff = dev.createTexture({W, H, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                             TextureUsage::RenderTarget | TextureUsage::CopySrc, "Cs800HaloOff"});
            auto outStream = dev.createTexture({W, H, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                                TextureUsage::RenderTarget | TextureUsage::CopySrc, "Cs800HaloStream"});

            StillSession st(ctx);
            UnifiedGraphConfig gOn{};
            gOn.simulate.stock_id        = "cinestill800t";
            gOn.simulate.gate_width_mm   = 36.0f;
            gOn.simulate.gate_height_mm  = 4.5f; // Isotropic 28.44 px/mm on 1024x128 strip
            gOn.simulate.enable_grain    = false;
            gOn.simulate.enable_halation = true;
            gOn.medium                   = SessionMediumKind::DigitalOutput;
            UnifiedGraphConfig gOff = gOn;
            gOff.simulate.enable_halation = false;

            EXPECT_TRUE(st.render(sceneTex, 0xC58001ull, gOn, outOn).ok, "cinestill800t halation ON");
            EXPECT_TRUE(st.render(sceneTex, 0xC58001ull, gOff, outOff).ok, "cinestill800t halation OFF");
            auto pxOn  = readbackRGBA8(dev, outOn, W, H);
            auto pxOff = readbackRGBA8(dev, outOff, W, H);

            // Sample along CineStill's real multi-bounce skirt: +0.35 mm (+10 px) & +0.70 mm (+20 px) outside bar
            const size_t idxMid = (static_cast<size_t>(H / 2u) * W + (W / 2u + 20u)) * 4u;
            const size_t idxFar = (static_cast<size_t>(H / 2u) * W + (W / 2u + 30u)) * 4u;
            const int rMidOn = static_cast<int>(pxOn[idxMid + 0]);
            const int gMidOn = static_cast<int>(pxOn[idxMid + 1]);
            const int rFarOn = static_cast<int>(pxOn[idxFar + 0]);
            const int dRMid  = rMidOn - static_cast<int>(pxOff[idxMid + 0]);
            const int dRFar  = rFarOn - static_cast<int>(pxOff[idxFar + 0]);
            std::printf("  [cinestill800t halo] +0.35mm R=%d G=%d (dR=%+d), +0.70mm R=%d (dR=%+d)\n",
                        rMidOn, gMidOn, dRMid, rFarOn, dRFar);
            EXPECT_TRUE(rMidOn > rFarOn && dRMid >= 80 && dRFar >= 25 && rMidOn > gMidOn + 60,
                        "cinestill800t default halation produces strong, wide, crimson monotonic glow");

            // Still vs Stream parity with both halation lobes + emulsion turbidity active
            StreamSession str(ctx);
            StreamConfig scfg{};
            scfg.simulate                = gOn.simulate;
            scfg.medium                  = gOn.medium;
            scfg.digital_output          = gOn.digital_output;
            scfg.display                 = gOn.display;
            scfg.enable_temporal_stats   = false;
            EXPECT_TRUE(str.prepare(W, H, PixelFormat::RGBA8Unorm, scfg), "cinestill800t StreamSession prepare");
            EXPECT_TRUE(str.renderFrame(sceneTex, scfg, outStream).ok, "cinestill800t StreamSession render");
            auto pxStr = readbackRGBA8(dev, outStream, W, H);
            str.releaseResources();
            int maxDiff = 0;
            for (size_t i = 0; i < pxOn.size(); ++i) {
                maxDiff = std::max(maxDiff, std::abs(static_cast<int>(pxOn[i]) - static_cast<int>(pxStr[i])));
            }
            std::printf("  [cinestill800t Still vs Stream 2-lobe halo] maxDiff=%d/255\n", maxDiff);
            EXPECT_TRUE(maxDiff <= 2, "cinestill800t Still and Stream agree with 2-lobe halation active");

            dev.destroyTexture(sceneTex);
            dev.destroyTexture(outOn);
            dev.destroyTexture(outOff);
            dev.destroyTexture(outStream);
        }
    }

    // =========================================================================
    // Test 3: Output-Medium Optical MTF (Uniform Invariance, Edge Softening, ROI & Stream Parity)
    // =========================================================================
    std::cout << "--- Test 3: Output-Medium Optical MTF (LabScan / RA-4 / 2383 / CineonLog) ---\n";
    {
        constexpr uint32_t W = 3600u, H = 128u;
        // 3a. Uniform mid-grey invariance (LabScan MTF ON vs OFF -> 0/255!)
        std::vector<float> flat(static_cast<size_t>(W) * H * 4u, 0.18f);
        for (size_t i = 3; i < flat.size(); i += 4) flat[i] = 1.0f;
        auto flatTex = uploadSceneRGBA32F(dev, W, H, flat, "FlatMedMtfScene");
        auto outA = dev.createTexture({W, H, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                       TextureUsage::RenderTarget | TextureUsage::CopySrc, "MedMtfOutA"});
        auto outB = dev.createTexture({W, H, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                       TextureUsage::RenderTarget | TextureUsage::CopySrc, "MedMtfOutB"});

        StillSession st(ctx);
        UnifiedGraphConfig gLabOn{};
        gLabOn.simulate.stock_id       = "portra400";
        gLabOn.simulate.gate_width_mm  = 36.0f;
        gLabOn.simulate.gate_height_mm = 1.28f;
        gLabOn.simulate.enable_grain   = false;
        gLabOn.medium                  = SessionMediumKind::LabScan;
        UnifiedGraphConfig gLabOff = gLabOn;
        gLabOff.scan_print.scan_mtf_sigma_mm = 0.0f;

        EXPECT_TRUE(st.render(flatTex, 0xF1A7001ull, gLabOn, outA).ok, "LabScan flat MTF ON");
        EXPECT_TRUE(st.render(flatTex, 0xF1A7001ull, gLabOff, outB).ok, "LabScan flat MTF OFF");
        auto pxA = readbackRGBA8(dev, outA, W, H);
        auto pxB = readbackRGBA8(dev, outB, W, H);
        uint32_t flatMaxDiff = 0;
        for (size_t i = 0; i < pxA.size(); ++i) {
            flatMaxDiff = std::max<uint32_t>(flatMaxDiff, static_cast<uint32_t>(std::abs(int(pxA[i]) - int(pxB[i]))));
        }
        std::printf("  [LabScan uniform invariance] maxDiff=%u/255\n", flatMaxDiff);
        EXPECT_TRUE(flatMaxDiff == 0u, "Output-medium MTF is 0/255 invariant on uniform fields");

        // 3b. Sharp edge softening + ROI 0/255 parity + Still/Stream <= 2/255 parity on LabScan & RA-4
        std::vector<float> edge(static_cast<size_t>(W) * H * 4u, 0.08f);
        for (uint32_t y = 0; y < H; ++y) {
            for (uint32_t x = 0; x < W; ++x) {
                const size_t o = (static_cast<size_t>(y) * W + x) * 4u;
                const float v = (x < W / 2u) ? 0.06f : 0.42f;
                edge[o + 0] = v; edge[o + 1] = v; edge[o + 2] = v; edge[o + 3] = 1.0f;
            }
        }
        auto edgeTex = uploadSceneRGBA32F(dev, W, H, edge, "EdgeMedMtfScene");
        // Disable emulsion MTF & DIR so we isolate pure output-medium MTF cleanly!
        gLabOn.simulate.enable_mtf = false; gLabOn.simulate.enable_dir = false; gLabOn.simulate.enable_halation = false;
        gLabOff.simulate = gLabOn.simulate;

        EXPECT_TRUE(st.render(edgeTex, 0xED6E001ull, gLabOn, outA).ok, "LabScan edge MTF ON");
        EXPECT_TRUE(st.render(edgeTex, 0xED6E001ull, gLabOff, outB).ok, "LabScan edge MTF OFF");
        auto pxEdgeOn  = readbackRGBA8(dev, outA, W, H);
        auto pxEdgeOff = readbackRGBA8(dev, outB, W, H);
        std::vector<double> pOn(64), pOff(64);
        for (size_t i = 0; i < 64; ++i) {
            const uint32_t x = W / 2u - 32u + static_cast<uint32_t>(i);
            pOn[i]  = static_cast<double>(pxEdgeOn[(static_cast<size_t>(H / 2u) * W + x) * 4u + 1u]) / 255.0;
            pOff[i] = static_cast<double>(pxEdgeOff[(static_cast<size_t>(H / 2u) * W + x) * 4u + 1u]) / 255.0;
        }
        const double wOn  = measureEdgeWidth1090Px(pOn);
        const double wOff = measureEdgeWidth1090Px(pOff);
        std::printf("  [LabScan edge width] MTF OFF=%.2f px -> MTF ON=%.2f px\n", wOff, wOn);
        EXPECT_TRUE(wOn > wOff + 0.35, "LabScan output-medium MTF measurably softens sharp edge");

        // ROI 0/255 parity across edge with LabScan MTF active
        constexpr uint32_t kRoiX = W / 2u - 32u, kRoiY = 32u, kRoiW = 64u, kRoiH = 64u;
        auto roiOut = dev.createTexture({kRoiW, kRoiH, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                         TextureUsage::RenderTarget | TextureUsage::CopySrc, "MedMtfRoiOut"});
        EXPECT_TRUE(st.render(edgeTex, 0xED6E001ull, gLabOn, roiOut, {kRoiX, kRoiY, kRoiW, kRoiH}).ok, "LabScan ROI render");
        auto pxRoi = readbackRGBA8(dev, roiOut, kRoiW, kRoiH);
        uint32_t roiMaxErr = 0;
        for (uint32_t y = 0; y < kRoiH; ++y) {
            for (uint32_t x = 0; x < kRoiW; ++x) {
                for (int c = 0; c < 3; ++c) {
                    const uint8_t a = pxRoi[(y * kRoiW + x) * 4u + c];
                    const uint8_t b = pxEdgeOn[((y + kRoiY) * W + (x + kRoiX)) * 4u + c];
                    roiMaxErr = std::max<uint32_t>(roiMaxErr, static_cast<uint32_t>(std::abs(int(a) - int(b))));
                }
            }
        }
        std::printf("  [LabScan ROI parity] maxErr=%u/255\n", roiMaxErr);
        EXPECT_TRUE(roiMaxErr == 0u, "StillSession ROI with LabScan medium MTF matches full frame to 0/255");

        // StreamSession parity <= 2/255 on LabScan & RA-4
        for (auto med : {SessionMediumKind::LabScan, SessionMediumKind::ReflectionPaperColor}) {
            UnifiedGraphConfig gStill = gLabOn;
            gStill.medium = med;
            gStill.simulate.enable_mtf = true; gStill.simulate.enable_dir = true; gStill.simulate.enable_halation = true;
            EXPECT_TRUE(st.render(edgeTex, 0xED6E002ull + static_cast<uint64_t>(med), gStill, outA).ok, "Still medium parity ref");
            auto pxSt = readbackRGBA8(dev, outA, W, H);

            StreamConfig sc{};
            sc.simulate              = gStill.simulate;
            sc.medium                = med;
            sc.paper_color           = gStill.paper_color;
            sc.scan_print            = gStill.scan_print;
            sc.display               = gStill.display;
            sc.enable_temporal_stats = false;
            StreamSession str(ctx);
            EXPECT_TRUE(str.prepare(W, H, PixelFormat::RGBA8Unorm, sc), "Stream medium MTF prepare");
            EXPECT_TRUE(str.renderFrame(edgeTex, sc, outB).ok, "Stream medium MTF render");
            auto pxStr = readbackRGBA8(dev, outB, W, H);
            str.releaseResources();

            uint32_t stDiff = 0;
            for (size_t i = 0; i < pxSt.size(); ++i) {
                stDiff = std::max<uint32_t>(stDiff, static_cast<uint32_t>(std::abs(int(pxSt[i]) - int(pxStr[i]))));
            }
            std::printf("  [Still vs Stream medium=%u w/ MTF] maxDiff=%u/255\n", static_cast<unsigned>(med), stDiff);
            EXPECT_TRUE(stDiff <= 2u, "StreamSession with output-medium MTF matches StillSession within <= 2/255");
        }

        dev.destroyTexture(flatTex);
        dev.destroyTexture(edgeTex);
        dev.destroyTexture(outA);
        dev.destroyTexture(outB);
        dev.destroyTexture(roiOut);
    }

    // =========================================================================
    // Test 4: Optional 35mm Taking-Lens Optics in FilmLens (Off by Default + C ABI)
    // =========================================================================
    std::cout << "--- Test 4: Optional 35mm Taking-Lens Optics in FilmLens ---\n";
    {
        // 4a. Off by default!
        FilmLensConfig defaultLens{};
        EXPECT_TRUE(!defaultLens.isActive(), "FilmLensConfig is OFF by default (pure film emulsion)");

        // 4b. Uniform-field energy conservation (< 1e-4 linear)
        constexpr uint32_t W = 1024u, H = 128u;
        std::vector<float> flat(static_cast<size_t>(W) * H * 4u, 0.18f);
        for (size_t i = 3; i < flat.size(); i += 4) flat[i] = 1.0f;
        auto flatIn  = uploadSceneRGBA32F(dev, W, H, flat, "LensFlatIn");
        auto flatOut = dev.createTexture({W, H, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                          TextureUsage::Sampled | TextureUsage::Storage | TextureUsage::CopySrc, "LensFlatOut"});

        FilmLensConfig classic{};
        applyLensOpticsPreset(classic, LensOpticsPreset::Classic35mm);
        EXPECT_TRUE(classic.isActive(), "Classic35mm lens preset activates FilmLens");
        EXPECT_TRUE(ctx.lensPipeline().apply(flatIn, classic, flatOut), "FilmLens Classic35mm apply on uniform scene");
        auto outFlat = readbackRGBA32F(dev, flatOut, W, H);
        float maxFlatErr = 0.0f;
        for (uint32_t y = 8; y < H - 8; ++y) {
            for (uint32_t x = 8; x < W - 8; ++x) {
                for (int c = 0; c < 3; ++c) {
                    maxFlatErr = std::max(maxFlatErr, std::abs(outFlat[(y * W + x) * 4u + c] - 0.18f));
                }
            }
        }
        std::printf("  [FilmLens Classic35mm uniform invariance] maxErr=%.6f linear\n", maxFlatErr);
        EXPECT_TRUE(maxFlatErr < 1e-4f, "Classic35mm lens MTF + glare strictly preserves uniform radiance");

        // 4c. Sharp +5 EV edge softens & adds local pre-gate highlight glare
        std::vector<float> step5(static_cast<size_t>(W) * H * 4u, 0.02f);
        for (uint32_t y = 0; y < H; ++y) {
            for (uint32_t x = 0; x < W; ++x) {
                const size_t o = (static_cast<size_t>(y) * W + x) * 4u;
                const float v = (x < W / 2u) ? 0.02f : 5.76f;
                step5[o + 0] = v; step5[o + 1] = v; step5[o + 2] = v; step5[o + 3] = 1.0f;
            }
        }
        auto stepIn = uploadSceneRGBA32F(dev, W, H, step5, "LensStepIn");
        EXPECT_TRUE(ctx.lensPipeline().apply(stepIn, classic, flatOut), "FilmLens Classic35mm apply on +5 EV edge");
        auto outStep = readbackRGBA32F(dev, flatOut, W, H);
        const float glareAtMinus2 = outStep[(static_cast<size_t>(H / 2u) * W + (W / 2u - 2u)) * 4u + 1u];
        const float shadowInner   = outStep[(static_cast<size_t>(H / 2u) * W + (W / 2u - 16u)) * 4u + 1u];
        const float farDark       = outStep[(static_cast<size_t>(H / 2u) * W + 16u) * 4u + 1u];
        std::printf("  [FilmLens Classic35mm +5EV pre-gate glare] farDark=%.4f, at -2px(-140um)=%.4f, at -16px(-1.1mm)=%.4f linear\n",
                    farDark, glareAtMinus2, shadowInner);
        EXPECT_TRUE(glareAtMinus2 > farDark + 0.005f && shadowInner < farDark + 0.002f,
                    "Classic35mm lens local glare lifts adjacent highlight edge without fogging backlit shadow interiors");

        // 4d. C ABI preset & override round-trip
        ff_context_desc_t cdesc{};
        cdesc.backend = test_gpu_backend(argv[2]);
        cdesc.compiled_shader_dir = argv[2];
        cdesc.initial_pack_path = argv[1];
        ff_context_t cctx = nullptr;
        EXPECT_TRUE(ff_context_create(&cdesc, &cctx) == FF_OK && cctx != nullptr, "C ABI create context + mount pack");

        ff_graph_desc_t gd{};
        ff_graph_desc_init_default(&gd);
        EXPECT_TRUE(gd.lens_optics_preset == FF_LENS_OPTICS_NONE &&
                    gd.lens_mtf_sigma_mm == 0.0f &&
                    gd.lens_glare_strength == 0.0f,
                    "C ABI default ff_graph_desc_t leaves taking-lens optics OFF");
        gd.stock_id = "gold200";
        gd.enable_grain = 0;
        gd.medium = FF_MEDIUM_DIGITAL_OUTPUT;

        ff_surface_t cIn = nullptr, cOutNone = nullptr, cOutClassic = nullptr;
        ff_host_buffer_view_t inView{step5.data(), W, H, W * 16u, FF_FMT_RGBA32_FLOAT, 0u};
        EXPECT_TRUE(ff_surface_upload_host(cctx, &inView, &cIn) == FF_OK && cIn != nullptr, "C ABI upload host");
        EXPECT_TRUE(ff_surface_create(cctx, W, H, FF_FMT_RGBA8_UNORM, FF_USAGE_RENDER_TARGET | FF_USAGE_COPY_SRC, &cOutNone) == FF_OK, "C ABI out none");
        EXPECT_TRUE(ff_surface_create(cctx, W, H, FF_FMT_RGBA8_UNORM, FF_USAGE_RENDER_TARGET | FF_USAGE_COPY_SRC, &cOutClassic) == FF_OK, "C ABI out classic");

        ff_session_still_t cStill = nullptr;
        EXPECT_TRUE(ff_session_still_create(cctx, 512u, &cStill) == FF_OK, "C ABI still session");
        ff_still_render_result_t r0{}, r1{};
        EXPECT_TRUE(ff_still_render(cStill, cIn, 0xCA01ull, &gd, nullptr, cOutNone, &r0) == FF_OK, "C ABI render None");
        gd.lens_optics_preset = FF_LENS_OPTICS_CLASSIC_35MM;
        EXPECT_TRUE(ff_still_render(cStill, cIn, 0xCA01ull, &gd, nullptr, cOutClassic, &r1) == FF_OK, "C ABI render Classic35mm");

        std::vector<uint8_t> cPx0(static_cast<size_t>(W) * H * 4u, 0), cPx1(static_cast<size_t>(W) * H * 4u, 0);
        ff_host_buffer_view_t outV0{cPx0.data(), W, H, W * 4u, FF_FMT_RGBA8_UNORM, 1u};
        ff_host_buffer_view_t outV1{cPx1.data(), W, H, W * 4u, FF_FMT_RGBA8_UNORM, 1u};
        EXPECT_TRUE(ff_surface_readback_host(cctx, cOutNone, &outV0) == FF_OK, "C ABI readback None");
        EXPECT_TRUE(ff_surface_readback_host(cctx, cOutClassic, &outV1) == FF_OK, "C ABI readback Classic35mm");
        const size_t probeIdx = (static_cast<size_t>(H / 2u) * W + (W / 2u - 2u)) * 4u + 1u;
        std::printf("  [C ABI Classic35mm vs None @ -2px(-140um) G] None=%u, Classic35mm=%u\n", cPx0[probeIdx], cPx1[probeIdx]);
        EXPECT_TRUE(cPx1[probeIdx] > cPx0[probeIdx] + 4u,
                    "C ABI FF_LENS_OPTICS_CLASSIC_35MM visibly melts +5 EV highlight compared to pure emulsion");

        ff_session_still_destroy(cStill);
        ff_surface_destroy(cctx, cOutClassic);
        ff_surface_destroy(cctx, cOutNone);
        ff_surface_destroy(cctx, cIn);
        ff_context_destroy(cctx);

        dev.destroyTexture(flatIn);
        dev.destroyTexture(flatOut);
        dev.destroyTexture(stepIn);
    }

    // =========================================================================
    // Test 5: Screen (DigitalOutput) Blue-Sky Purple-Grain Suppression
    // =========================================================================
    std::cout << "--- Test 5: Screen (DigitalOutput) Blue-Sky Purple-Grain Suppression ---\n";
    {
        constexpr uint32_t W = 512u, H = 512u; // 5.12 x 5.12 mm @ 100 px/mm (35mm 3600px equivalent)
        // Rich blue sky + mid blue sky (top half rich_blue, bottom half mid_sky)
        std::vector<float> sky(static_cast<size_t>(W) * H * 4u, 1.0f);
        for (uint32_t y = 0; y < H; ++y) {
            const bool top = (y < H / 2u);
            const float r = top ? 0.09f : 0.16f;
            const float g = top ? 0.22f : 0.35f;
            const float b = top ? 0.58f : 0.85f;
            for (uint32_t x = 0; x < W; ++x) {
                const size_t o = (static_cast<size_t>(y) * W + x) * 4u;
                sky[o + 0] = r; sky[o + 1] = g; sky[o + 2] = b; sky[o + 3] = 1.0f;
            }
        }
        auto skyIn  = uploadSceneRGBA32F(dev, W, H, sky, "BlueSkyGrainScene");
        auto skyOut = dev.createTexture({W, H, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                         TextureUsage::RenderTarget | TextureUsage::CopySrc, "BlueSkyGrainOut"});

        StillSession st(ctx);
        for (const char* sid : {"portra400", "gold200"}) {
            UnifiedGraphConfig g{};
            g.simulate.stock_id       = sid;
            g.simulate.gate_width_mm  = 5.12f;
            g.simulate.gate_height_mm = 5.12f;
            g.simulate.enable_grain   = true;
            g.simulate.frame_seed     = 42u;
            g.medium                  = SessionMediumKind::DigitalOutput;
            EXPECT_TRUE(st.render(skyIn, 0x5A70001ull, g, skyOut).ok, "Screen blue-sky render");
            auto px = readbackRGBA8(dev, skyOut, W, H);

            auto evalRegion = [&](uint32_t y0, uint32_t y1, double& outPurpStd, double& outB8Std, double& outCorrRG) {
                const uint32_t x0 = 32u, x1 = W - 32u;
                double mR = 0.0, mG = 0.0, mP = 0.0;
                const double n = static_cast<double>((y1 - y0) * (x1 - x0));
                for (uint32_t y = y0; y < y1; ++y) {
                    for (uint32_t x = x0; x < x1; ++x) {
                        const size_t o = (static_cast<size_t>(y) * W + x) * 4u;
                        const double r = px[o + 0], gg = px[o + 1], bb = px[o + 2];
                        mR += r; mG += gg; mP += 0.5 * (r + bb) - gg;
                    }
                }
                mR /= n; mG /= n; mP /= n;
                double vR = 0.0, vG = 0.0, cRG = 0.0, vP = 0.0;
                for (uint32_t y = y0; y < y1; ++y) {
                    for (uint32_t x = x0; x < x1; ++x) {
                        const size_t o = (static_cast<size_t>(y) * W + x) * 4u;
                        const double r = px[o + 0] - mR, gg = px[o + 1] - mG;
                        const double p = (0.5 * (px[o + 0] + px[o + 2]) - px[o + 1]) - mP;
                        vR += r * r; vG += gg * gg; cRG += r * gg; vP += p * p;
                    }
                }
                outPurpStd = std::sqrt(vP / n);
                outCorrRG  = (vR > 1e-6 && vG > 1e-6) ? (cRG / std::sqrt(vR * vG)) : 0.0;

                // 8x8 macro blotch std on purple excess
                double bSum = 0.0, bSq = 0.0;
                size_t bCnt = 0;
                for (uint32_t by = y0; by + 8u <= y1; by += 8u) {
                    for (uint32_t bx = x0; bx + 8u <= x1; bx += 8u) {
                        double acc = 0.0;
                        for (uint32_t dy = 0; dy < 8u; ++dy) {
                            for (uint32_t dx = 0; dx < 8u; ++dx) {
                                const size_t o = (static_cast<size_t>(by + dy) * W + (bx + dx)) * 4u;
                                acc += (0.5 * (px[o + 0] + px[o + 2]) - px[o + 1]) - mP;
                            }
                        }
                        const double v = acc / 64.0;
                        bSum += v; bSq += v * v; ++bCnt;
                    }
                }
                const double bMean = bSum / static_cast<double>(bCnt);
                outB8Std = std::sqrt(std::max(bSq / static_cast<double>(bCnt) - bMean * bMean, 0.0));
            };

            double pRich = 0.0, b8Rich = 0.0, rgRich = 0.0;
            double pMid  = 0.0, b8Mid  = 0.0, rgMid  = 0.0;
            evalRegion(32u, H / 2u - 32u, pRich, b8Rich, rgRich);
            evalRegion(H / 2u + 32u, H - 32u, pMid, b8Mid, rgMid);
            std::printf("  [%s Screen sky] rich_blue: purpleStd=%.2f 8x8=%.2f corrRG=%+.2f | mid_sky: purpleStd=%.2f 8x8=%.2f corrRG=%+.2f\n",
                        sid, pRich, b8Rich, rgRich, pMid, b8Mid, rgMid);
            // Prior regression had rich_blue purpleStd=14.0-14.4, 8x8=2.3-2.6, corrRG=-0.62 and mid_sky corrRG=-0.45!
            EXPECT_TRUE(pRich < 8.5 && b8Rich < 1.45 && rgRich > -0.15,
                        "Screen rich blue sky avoids anti-correlated purple grain blotches");
            EXPECT_TRUE(pMid < 9.5 && b8Mid < 1.65 && rgMid > 0.35,
                        "Screen mid blue sky maintains positive R/G correlation and fine clean grain");
        }

        dev.destroyTexture(skyIn);
        dev.destroyTexture(skyOut);
    }

    // =========================================================================
    // Test 6: Glow amount, output softness and the halation tail as settings
    // =========================================================================
    std::cout << "--- Test 6: Emulsion glow scale, output softness scale, wide halation tail ---\n";
    {
        auto p400 = ctx.pack().resolveFilmStock("portra400");
        EXPECT_TRUE(p400.has_value(), "resolve portra400");
        if (p400) {
            const auto stockTurb = resolveEmulsionTurbidity(*p400, true);
            const auto offTurb   = resolveEmulsionTurbidity(*p400, true, 0.0f);
            const auto halfTurb  = resolveEmulsionTurbidity(*p400, true, 0.5f);
            const auto twiceTurb = resolveEmulsionTurbidity(*p400, true, 2.0f);
            EXPECT_TRUE(stockTurb.active && stockTurb.weights_rgb[0] > 0.0f, "portra400 scatters in its emulsion");
            EXPECT_TRUE(!offTurb.active, "an emulsion glow of 0 switches the scatter off");
            EXPECT_TRUE(std::abs(halfTurb.weights_rgb[0] - 0.5f * stockTurb.weights_rgb[0]) < 1e-5f,
                        "an emulsion glow of 0.5 halves the scattered share");
            EXPECT_TRUE(twiceTurb.weights_rgb[0] > stockTurb.weights_rgb[0]
                            && twiceTurb.weights_rgb[0] <= 2.0f * stockTurb.weights_rgb[0] + 1e-5f,
                        "an emulsion glow of 2 scatters more, at most twice the stock's share");
            EXPECT_TRUE(std::abs(twiceTurb.wide_mm[0] - 2.0f * stockTurb.wide_mm[0]) < 1e-6f
                            && std::abs(halfTurb.near_mm[0] - 0.5f * stockTurb.near_mm[0]) < 1e-6f,
                        "an emulsion glow carries the scatter in proportion: twice as far at 2, half as far at 0.5");
        }

        EXPECT_TRUE(std::abs(resolveMediumMtfMM(-1.0f, 0.007f) - 0.007f) < 1e-7f, "-1 is the medium's own blur");
        EXPECT_TRUE(std::abs(resolveMediumMtfMM(-0.5f, 0.007f) - 0.0035f) < 1e-7f, "-0.5 is half the medium's blur");
        EXPECT_TRUE(std::abs(resolveMediumMtfMM(-2.0f, 0.007f) - 0.014f) < 1e-7f, "-2 is twice the medium's blur");
        EXPECT_TRUE(resolveMediumMtfMM(0.0f, 0.007f) == 0.0f, "0 switches the medium's blur off");
        EXPECT_TRUE(mediumMtfSettingForScale(0.0f) == 0.0f && mediumMtfSettingForScale(1.0f) == -1.0f
                        && mediumMtfSettingForScale(1.5f) == -1.5f,
                    "an output softness scale maps onto the medium blur setting");

        ff_graph_desc_t gd;
        ff_graph_desc_init_default(&gd);
        ff_stream_desc_t sd;
        ff_stream_desc_init_default(&sd);
        EXPECT_TRUE(gd.emulsion_glow_scale == 1.0f && gd.output_softness_scale == 1.0f
                        && sd.emulsion_glow_scale == 1.0f && sd.output_softness_scale == 1.0f,
                    "C API descriptors start at the stock's glow and the medium's softness");

        // The halo's long multi-bounce tail: 1.0 mm outside a +8 EV edge the red record is still
        // visibly lifted on default cinestill800t, and shifting return into the narrower lobe shortens the tail.
        auto cs800 = ctx.pack().resolveFilmStock("cinestill800t");
        EXPECT_TRUE(cs800.has_value(), "resolve cinestill800t");
        if (cs800) {
            constexpr uint32_t W = 3600u, H = 64u; // 100 px/mm on a 36 mm gate
            std::vector<float> pix(static_cast<size_t>(W) * H * 4u, 0.02f);
            for (uint32_t y = 0; y < H; ++y) {
                for (uint32_t x = 0; x < W; ++x) {
                    const size_t o = (static_cast<size_t>(y) * W + x) * 4u;
                    pix[o + 3] = 1.0f;
                    if (x >= W / 2u) pix[o + 0] = pix[o + 1] = pix[o + 2] = 46.08f;
                }
            }
            auto sceneTex = uploadSceneRGBA32F(dev, W, H, pix, "HaloTailScene");
            auto outDef  = dev.createTexture({W, H, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                              TextureUsage::RenderTarget | TextureUsage::CopySrc, "HaloTailDef"});
            auto outWide = dev.createTexture({W, H, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                              TextureUsage::RenderTarget | TextureUsage::CopySrc, "HaloTailWide"});
            auto outNear = dev.createTexture({W, H, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                              TextureUsage::RenderTarget | TextureUsage::CopySrc, "HaloTailNear"});
            StillSession st(ctx);
            UnifiedGraphConfig gDef{};
            gDef.simulate.stock_id       = "cinestill800t";
            gDef.simulate.gate_width_mm  = 36.0f;
            gDef.simulate.gate_height_mm = 0.64f;
            gDef.simulate.enable_grain   = false;
            gDef.medium                  = SessionMediumKind::DigitalOutput;
            UnifiedGraphConfig gWide = gDef;
            gWide.simulate.halation_near_share = 0.0f;
            UnifiedGraphConfig gNear = gDef;
            gNear.simulate.halation_near_share = 0.95f;
            EXPECT_TRUE(st.render(sceneTex, 0x7A11001ull, gDef, outDef).ok, "cinestill800t default 2-lobe halation");
            EXPECT_TRUE(st.render(sceneTex, 0x7A11001ull, gWide, outWide).ok, "cinestill800t wide-lobe halation");
            EXPECT_TRUE(st.render(sceneTex, 0x7A11001ull, gNear, outNear).ok, "cinestill800t near-lobe halation");
            auto pxDef  = readbackRGBA8(dev, outDef, W, H);
            auto pxWide = readbackRGBA8(dev, outWide, W, H);
            auto pxNear = readbackRGBA8(dev, outNear, W, H);
            auto red = [&](const std::vector<uint8_t>& px, uint32_t x) {
                return static_cast<int>(px[(static_cast<size_t>(H / 2u) * W + x) * 4u]);
            };
            const uint32_t xTail = W / 2u - 120u, xFar = W / 2u - 800u; // 1.2 mm and 8 mm into the dark side
            const int tailDef  = red(pxDef, xTail) - red(pxDef, xFar);
            const int tailWide = red(pxWide, xTail) - red(pxWide, xFar);
            const int tailNear = red(pxNear, xTail) - red(pxNear, xFar);
            std::printf("  [cinestill800t tail] red lift at 1.2 mm: default %+d, all-wide %+d, 95%% near %+d\n",
                        tailDef, tailWide, tailNear);
            EXPECT_TRUE(tailDef >= 25, "default cinestill800t halo still lifts red 1.2 mm outside a +8 EV edge");
            EXPECT_TRUE(tailWide > tailDef && tailDef > tailNear,
                        "moving the return into the narrower lobe monotonically shortens the far tail");
            dev.destroyTexture(sceneTex);
            dev.destroyTexture(outDef);
            dev.destroyTexture(outWide);
            dev.destroyTexture(outNear);
        }
    }

    // =========================================================================
    // Test 7: Physical Film-Stack Halation (TIR Caustic Ring, 81-Band Spectral
    //         Launch, Remjet Stripping, Pressure Plate, Format Support,
    //         Maskless Phoenix 200, Additive Blend, ROI & Stream Parity)
    // =========================================================================
    std::cout << "--- Test 7: Physical Film-Stack Halation Physics & Chemistry Suite ---\n";
    {
        auto cs800 = ctx.pack().resolveFilmStock("cinestill800t");
        auto v500  = ctx.pack().resolveFilmStock("vision500t");
        auto phx   = ctx.pack().resolveFilmStock("phoenix200");
        auto tx400 = ctx.pack().resolveFilmStock("trix400");
        EXPECT_TRUE(cs800.has_value() && v500.has_value() && phx.has_value() && tx400.has_value(),
                    "resolve cinestill800t, vision500t, phoenix200, and trix400");

        if (cs800 && v500 && phx && tx400) {
            // 7a. Analytical solver physics: Remjet stripping, Pressure Plate shielding, Format overrides, Phoenix 200
            {
                FilmSimulateParams vIntact{}, vStripped{}, vPP{};
                vIntact.stock_id   = "vision500t"; vIntact.anti_halation_scale = 1.0f;
                vStripped.stock_id = "vision500t"; vStripped.anti_halation_scale = 0.0f;
                vPP.stock_id       = "vision500t"; vPP.anti_halation_scale = 1.0f; vPP.pressure_plate_reflectance = 0.85f;
                const auto hVIntact   = resolveEffectiveHalation(*v500, vIntact);
                const auto hVStripped = resolveEffectiveHalation(*v500, vStripped);
                const auto hVPP       = resolveEffectiveHalation(*v500, vPP);
                std::printf("  [vision500t remjet] intact rR=%.5f ring=%d | stripped rR=%.4f ring=%d | intact+PP rR=%.5f\n",
                            hVIntact.r_live[0], int(hVIntact.ring_active),
                            hVStripped.r_live[0], int(hVStripped.ring_active),
                            hVPP.r_live[0]);
                EXPECT_TRUE(!hVIntact.ring_active && hVIntact.r_live[0] < 0.002f,
                            "intact Vision3 500T remjet suppresses TIR caustic ring and keeps rR < 0.002");
                EXPECT_TRUE(hVStripped.ring_active && hVStripped.r_live[0] > 0.12f,
                            "stripping Vision3 500T remjet (anti_halation_scale=0) opens TIR caustic ring & strong red return");
                EXPECT_TRUE(std::abs(hVPP.r_live[0] - hVIntact.r_live[0]) < 1e-4f,
                            "opaque carbon remjet completely shields camera pressure-plate bounce");

                FilmSimulateParams csNoPP{}, csHiPP{};
                csNoPP.stock_id = "cinestill800t"; csNoPP.pressure_plate_reflectance = 0.0f;
                csHiPP.stock_id = "cinestill800t"; csHiPP.pressure_plate_reflectance = 0.85f;
                const auto hCs0  = resolveEffectiveHalation(*cs800, csNoPP);
                const auto hCsPP = resolveEffectiveHalation(*cs800, csHiPP);
                std::printf("  [cinestill800t PP] pp=0 rR=%.4f wIn=%.3f | pp=0.85 rR=%.4f wIn=%.3f\n",
                            hCs0.r_live[0], hCs0.w_inner[0], hCsPP.r_live[0], hCsPP.w_inner[0]);
                EXPECT_TRUE(hCsPP.r_live[0] > hCs0.r_live[0] * 1.15f && hCsPP.w_inner[0] > hCs0.w_inner[0] + 0.05f,
                            "pressure plate on unbacked clear support significantly increases sub-critical inner return");

                // 81-band spectral centroid shift: halation red launch is redder than direct red sensitivity
                double directNum = 0.0, directDen = 0.0, haloNum = 0.0, haloDen = 0.0;
                for (size_t i = 0; i < kSpectralBands; ++i) {
                    const double wl = 380.0 + 5.0 * static_cast<double>(i);
                    const double sd = std::max(0.0, static_cast<double>(cs800->spectral_sensitivities[0][i]));
                    const double sh = std::max(0.0, static_cast<double>(hCs0.halo_spectral_sensitivities[0][i]));
                    directNum += wl * sd; directDen += sd;
                    haloNum   += wl * sh; haloDen   += sh;
                }
                const double cDirect = directNum / std::max(directDen, 1e-12);
                const double cHalo   = haloNum   / std::max(haloDen,   1e-12);
                std::printf("  [cinestill800t spectral] R centroid: direct=%.2f nm -> halo=%.2f nm\n", cDirect, cHalo);
                EXPECT_TRUE(cHalo >= cDirect + 0.5,
                            "81-band halation launch shifts R spectral sensitivity centroid red-ward through emulsion chemistry");

                // Format support physics: Tri-X 400 across 35mm GreyBase vs 120 ClearRearAH (100 um) vs 4x5 ESTAR (190 um, n=1.64)
                FilmSimulateParams tx35{}, tx120{}, tx45{};
                tx35.stock_id  = "trix400";
                tx120.stock_id = "trix400"; tx120.base_thickness_um_override = 100.0f; tx120.base_refractive_index_override = 1.48f; tx120.base_support_mode = 1u;
                tx45.stock_id  = "trix400"; tx45.base_thickness_um_override  = 190.0f; tx45.base_refractive_index_override  = 1.64f; tx45.base_support_mode  = 1u;
                const auto hTx35  = resolveEffectiveHalation(*tx400, tx35);
                const auto hTx120 = resolveEffectiveHalation(*tx400, tx120);
                const auto hTx45  = resolveEffectiveHalation(*tx400, tx45);
                std::printf("  [trix400 format] 35mm(grey) r=%.4f ring=%.3fmm | 120(100um) r=%.4f ring=%.3fmm | 4x5(190um ESTAR) r=%.4f ring=%.3fmm\n",
                            hTx35.r_live[0], hTx35.r_ring_mm[0],
                            hTx120.r_live[0], hTx120.r_ring_mm[0],
                            hTx45.r_live[0], hTx45.r_ring_mm[0]);
                EXPECT_TRUE(hTx120.r_ring_mm[0] > 0.15f && hTx45.r_ring_mm[0] > hTx120.r_ring_mm[0] * 1.25f,
                            "4x5 ESTAR (190 um, n=1.64) has wider TIR caustic radius than 120 acetate (100 um, n=1.48)");

                // Phoenix 200 maskless unbacked warm orange-yellow halation vs masked CineStill 800T
                FilmSimulateParams phxSim{};
                phxSim.stock_id = "phoenix200";
                const auto hPhx = resolveEffectiveHalation(*phx, phxSim);
                const float phxGR = hPhx.r_live[1] / std::max(hPhx.r_live[0], 1e-6f);
                const float csGR  = hCs0.r_live[1] / std::max(hCs0.r_live[0], 1e-6f);
                std::printf("  [phoenix200 maskless] r=(%.4f, %.4f, %.4f) G/R=%.3f vs cinestill G/R=%.3f ring=%d\n",
                            hPhx.r_live[0], hPhx.r_live[1], hPhx.r_live[2], phxGR, csGR, int(hPhx.ring_active));
                EXPECT_TRUE(hPhx.ring_active && hPhx.r_live[0] > 0.15f && hPhx.r_live[1] > 0.04f && phxGR > csGR * 4.0f,
                            "maskless unbacked Phoenix 200 exhibits strong warm orange-yellow halation (G/R >> masked CineStill)");

                // Tap-path dispatch gating: red-dominated CineStill uses 25-tap shared path (flags==0),
                // while multi-channel maskless Phoenix 200 retains 73-tap chromatic ring dispersion (flags==1).
                const auto rpCs  = buildHalationRingParams(hCs0, 960u, 540u, 36.0f);
                const auto rpPhx = buildHalationRingParams(hPhx, 960u, 540u, 36.0f);
                EXPECT_TRUE((rpCs.flags & 1u) == 0u && rpCs.ring_uv_x[0] > 0.005f,
                            "red-dominated CineStill 800T takes fast 25-tap shared TIR ring path with dominant red radius");
                EXPECT_TRUE((rpPhx.flags & 1u) == 1u,
                            "multi-channel maskless Phoenix 200 keeps chromatic per-channel TIR ring dispersion");
            }

            // 7b. GPU 2D TIR Caustic Ring Profile, Isotropic Aspect Symmetry, and Still vs Stream Parity
            {
                constexpr uint32_t S = 512u;
                std::vector<float> pt(static_cast<size_t>(S) * S * 4u, 0.01f);
                for (uint32_t y = 0; y < S; ++y) {
                    for (uint32_t x = 0; x < S; ++x) {
                        const size_t o = (static_cast<size_t>(y) * S + x) * 4u;
                        pt[o + 3] = 1.0f;
                        // Compact 2x2 px bright tungsten point source at center (256, 256)
                        if (x >= S / 2u - 1u && x <= S / 2u && y >= S / 2u - 1u && y <= S / 2u) {
                            pt[o + 0] = 200.0f;
                            pt[o + 1] = 100.0f;
                            pt[o + 2] = 40.0f;
                        }
                    }
                }
                auto ptTex = uploadSceneRGBA32F(dev, S, S, pt, "TirRingPoint");
                auto outStill  = dev.createTexture({S, S, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                                    TextureUsage::RenderTarget | TextureUsage::CopySrc, "TirRingStill"});
                auto outStream = dev.createTexture({S, S, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                                    TextureUsage::RenderTarget | TextureUsage::CopySrc, "TirRingStream"});
                auto outRoi    = dev.createTexture({128u, 128u, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                                    TextureUsage::RenderTarget | TextureUsage::CopySrc, "TirRingRoi"});

                StillSession st(ctx);
                UnifiedGraphConfig g{};
                g.simulate.stock_id            = "cinestill800t";
                g.simulate.gate_width_mm       = 12.0f; // 42.67 px/mm -> r_ring ~ 0.33 mm ~ 14 px
                g.simulate.gate_height_mm      = 12.0f;
                g.simulate.enable_grain        = false;
                g.simulate.enable_mtf          = false; // Isolate pure base-reflection TIR caustic ring!
                g.simulate.enable_dir          = false;
                g.simulate.enable_halation     = true;
                g.simulate.emulsion_glow_scale = 0.0f;
                g.medium                       = SessionMediumKind::DigitalOutput;
                EXPECT_TRUE(st.render(ptTex, 0x71A0001ull, g, outStill).ok, "TIR ring point-source still render");
                auto px = readbackRGBA8(dev, outStill, S, S);
                auto redAt = [&](uint32_t x, uint32_t y) {
                    return static_cast<int>(px[(static_cast<size_t>(y) * S + x) * 4u]);
                };
                const uint32_t cx = S / 2u, cy = S / 2u;
                const int rBg    = redAt(32u, cy);
                const int rInner = redAt(cx + 5u, cy);  // ~0.12 mm (inside critical cone)
                const int rPeakR = redAt(cx + 14u, cy); // ~0.33 mm (TIR caustic ring peak, +X)
                const int rPeakD = redAt(cx, cy + 14u); // ~0.33 mm (TIR caustic ring peak, +Y)
                std::printf("  [cinestill800t 2D TIR ring] bg=%d inner(0.12mm)=%d ring+X(0.33mm)=%d ring+Y(0.33mm)=%d\n",
                            rBg, rInner, rPeakR, rPeakD);
                EXPECT_TRUE(rPeakR > rInner + 10 && rPeakR > rBg + 40,
                            "point-source halation exhibits true 2D annular TIR caustic peak outside sub-critical inner shelf");
                EXPECT_TRUE(std::abs(rPeakR - rPeakD) <= 3,
                            "2D TIR caustic ring is circularly isotropic between X and Y axes");

                // ROI seam parity across the caustic ring
                RoiRect roi{cx - 64u, cy - 64u, 128u, 128u};
                EXPECT_TRUE(st.render(ptTex, 0x71A0001ull, g, outRoi, roi).ok, "TIR ring ROI render");
                auto pxRoi = readbackRGBA8(dev, outRoi, 128u, 128u);
                int maxRoiDiff = 0;
                for (uint32_t y = 0; y < 128u; ++y) {
                    for (uint32_t x = 0; x < 128u; ++x) {
                        for (int c = 0; c < 3; ++c) {
                            int a = pxRoi[(static_cast<size_t>(y) * 128u + x) * 4u + static_cast<size_t>(c)];
                            int b = px[(static_cast<size_t>(roi.y + y) * S + (roi.x + x)) * 4u + static_cast<size_t>(c)];
                            maxRoiDiff = std::max(maxRoiDiff, std::abs(a - b));
                        }
                    }
                }
                std::printf("  [cinestill800t TIR ring ROI parity] maxDiff=%d/255\n", maxRoiDiff);
                EXPECT_TRUE(maxRoiDiff == 0, "TIR caustic ring maintains 0/255 ROI parity");

                // Still vs Stream parity with TIR ring + spectral launch LUT
                StreamSession str(ctx);
                StreamConfig scfg{};
                scfg.simulate = g.simulate;
                scfg.medium   = g.medium;
                scfg.enable_temporal_stats = false;
                EXPECT_TRUE(str.prepare(S, S, PixelFormat::RGBA8Unorm, scfg), "TIR ring stream prepare");
                EXPECT_TRUE(str.renderFrame(ptTex, scfg, outStream).ok, "TIR ring stream render");
                auto pxS = readbackRGBA8(dev, outStream, S, S);
                int maxStrDiff = 0;
                for (size_t i = 0; i < px.size(); i += 4u) {
                    for (int c = 0; c < 3; ++c) {
                        maxStrDiff = std::max(maxStrDiff, std::abs(int(px[i + c]) - int(pxS[i + c])));
                    }
                }
                std::printf("  [cinestill800t TIR ring Still vs Stream] maxDiff=%d/255\n", maxStrDiff);
                EXPECT_TRUE(maxStrDiff <= 2, "TIR ring + spectral launch matches Still vs Stream within <= 2/255");

                dev.destroyTexture(ptTex);
                dev.destroyTexture(outStill);
                dev.destroyTexture(outStream);
                dev.destroyTexture(outRoi);
            }

            // 7c. Spectral Launch Purity (pure blue source does not cause bogus red bleed) +
            //     Uniform Neutral Field 0/255 Invariance + Additive Core Non-Darkening
            {
                constexpr uint32_t W = 256u, H = 64u;
                std::vector<float> blueBar(static_cast<size_t>(W) * H * 4u, 0.01f);
                std::vector<float> redBar(static_cast<size_t>(W) * H * 4u, 0.01f);
                std::vector<float> grey(static_cast<size_t>(W) * H * 4u, 0.18f);
                for (uint32_t y = 0; y < H; ++y) {
                    for (uint32_t x = 0; x < W; ++x) {
                        const size_t o = (static_cast<size_t>(y) * W + x) * 4u;
                        blueBar[o + 3] = redBar[o + 3] = grey[o + 3] = 1.0f;
                        if (x >= W / 2u - 6u && x <= W / 2u + 6u) {
                            blueBar[o + 0] = 0.01f; blueBar[o + 1] = 0.01f; blueBar[o + 2] = 40.0f;
                            redBar[o + 0]  = 40.0f; redBar[o + 1]  = 0.01f; redBar[o + 2]  = 0.01f;
                        }
                    }
                }
                auto texBlue = uploadSceneRGBA32F(dev, W, H, blueBar, "SpecHaloBlue");
                auto texRed  = uploadSceneRGBA32F(dev, W, H, redBar,  "SpecHaloRed");
                auto texGrey = uploadSceneRGBA32F(dev, W, H, grey,    "SpecHaloGrey");
                auto outA = dev.createTexture({W, H, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                               TextureUsage::RenderTarget | TextureUsage::CopySrc, "SpecHaloOutA"});
                auto outB = dev.createTexture({W, H, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                               TextureUsage::RenderTarget | TextureUsage::CopySrc, "SpecHaloOutB"});

                StillSession st(ctx);
                UnifiedGraphConfig g{};
                g.simulate.stock_id            = "cinestill800t";
                g.simulate.gate_width_mm       = 16.0f;
                g.simulate.gate_height_mm      = 4.0f;
                g.simulate.enable_grain        = false;
                g.simulate.enable_mtf          = false;
                g.simulate.enable_dir          = false;
                g.simulate.emulsion_glow_scale = 0.0f;
                g.medium                       = SessionMediumKind::DigitalOutput;

                EXPECT_TRUE(st.render(texRed,  0x5EC001ull, g, outA).ok, "spectral launch red bar");
                EXPECT_TRUE(st.render(texBlue, 0x5EC002ull, g, outB).ok, "spectral launch blue bar");
                auto pxR = readbackRGBA8(dev, outA, W, H);
                auto pxB = readbackRGBA8(dev, outB, W, H);
                const size_t probe = (static_cast<size_t>(H / 2u) * W + (W / 2u + 12u)) * 4u;
                const size_t far   = (static_cast<size_t>(H / 2u) * W + 8u) * 4u;
                const int dR_from_red  = int(pxR[probe + 0]) - int(pxR[far + 0]);
                const int dR_from_blue = int(pxB[probe + 0]) - int(pxB[far + 0]);
                std::printf("  [spectral launch] red bar dR=%+d | pure blue bar dR=%+d\n", dR_from_red, dR_from_blue);
                EXPECT_TRUE(dR_from_red >= 80 && dR_from_blue <= 6,
                            "81-band spectral launch produces crimson glow from red light without bogus bleed from pure blue");

                // Uniform 18% grey field invariance: halation ON (nominal) vs OFF must be 0/255
                UnifiedGraphConfig gOff = g;
                gOff.simulate.enable_halation = false;
                EXPECT_TRUE(st.render(texGrey, 0x5EC003ull, g,    outA).ok, "uniform grey halation ON");
                EXPECT_TRUE(st.render(texGrey, 0x5EC003ull, gOff, outB).ok, "uniform grey halation OFF");
                auto pxGOn  = readbackRGBA8(dev, outA, W, H);
                auto pxGOff = readbackRGBA8(dev, outB, W, H);
                int maxGreyDiff = 0;
                for (size_t i = 0; i < pxGOn.size(); ++i) {
                    maxGreyDiff = std::max(maxGreyDiff, std::abs(int(pxGOn[i]) - int(pxGOff[i])));
                }
                std::printf("  [cinestill800t uniform grey invariance] maxDiff=%d/255\n", maxGreyDiff);
                EXPECT_TRUE(maxGreyDiff == 0, "baseline-normalized additive halation preserves 0/255 uniform neutral field invariance");

                // Additive blend non-darkening: boosting halation_scale from 1x -> 4x MUST NOT darken the highlight core!
                UnifiedGraphConfig gBoost = g;
                gBoost.simulate.halation_scale = 4.0f;
                // Use a mid-bright highlight (+1 EV red bar) so the core is below shoulder saturation
                std::vector<float> midBar(static_cast<size_t>(W) * H * 4u, 0.02f);
                for (uint32_t y = 0; y < H; ++y) {
                    for (uint32_t x = 0; x < W; ++x) {
                        const size_t o = (static_cast<size_t>(y) * W + x) * 4u;
                        midBar[o + 3] = 1.0f;
                        if (x >= W / 2u - 1u && x <= W / 2u + 1u) {
                            midBar[o + 0] = 0.50f; midBar[o + 1] = 0.50f; midBar[o + 2] = 0.50f;
                        }
                    }
                }
                auto texMid = uploadSceneRGBA32F(dev, W, H, midBar, "AdditiveCoreTest");
                EXPECT_TRUE(st.render(texMid, 0x5EC004ull, g,      outA).ok, "additive core 1x");
                EXPECT_TRUE(st.render(texMid, 0x5EC004ull, gBoost, outB).ok, "additive core 4x");
                auto pxC1 = readbackRGBA8(dev, outA, W, H);
                auto pxC4 = readbackRGBA8(dev, outB, W, H);
                const size_t core = (static_cast<size_t>(H / 2u) * W + W / 2u) * 4u;
                std::printf("  [additive core] halation 1x core R=%d -> 4x core R=%d\n", int(pxC1[core]), int(pxC4[core]));
                EXPECT_TRUE(int(pxC4[core]) >= int(pxC1[core]),
                            "additive halation return never darkens sharp highlight core when boosting halation_scale");

                dev.destroyTexture(texBlue);
                dev.destroyTexture(texRed);
                dev.destroyTexture(texGrey);
                dev.destroyTexture(texMid);
                dev.destroyTexture(outA);
                dev.destroyTexture(outB);
            }
        }
    }

    if (g_failures > 0) {
        std::cerr << "\n[VOGEL EMULSION OPTICS RESULT] FAILED with " << g_failures << " failure(s).\n";
        return 1;
    }
    std::cout << "\n[VOGEL EMULSION OPTICS RESULT] ALL TESTS PASSED (0 failures).\n";
    return 0;
}
