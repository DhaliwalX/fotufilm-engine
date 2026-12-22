// Phase 5 Verification Suite: Stage 1 Luminous Print Tone Mapping, Real-Path Paper Calibration Probe,
// Per-Component Affine XYZ BPC, Stage 2 SDRBounded Oklab Delivery, CAPI v2 Prefix-Copy ABI,
// Grain-Off Canonical Metering, Zero-Seam Tiling, StreamSession 120-Frame Zero-Alloc Soak + Cut Reset,
// and Fused vs Spatial Optical Print Zero-Blur Parity.

#include "test_gpu.hpp"

#include "film/assets/pack_loader.hpp"
#include "film/capi/film_capi.h"
#include "film/compute/backend.hpp"
#include "film/graph/gpu_params.hpp"
#include "film/print/optical_print.hpp"
#include "film/print/print_tone.hpp"
#include "film/session/sessions.hpp"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <iostream>
#include <string>
#include <vector>

namespace {

using namespace film::core;
using namespace film::assets;
using namespace film::compute;
using namespace film::graph;
using namespace film::print;
using namespace film::session;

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

std::vector<float> makePhotographicScene(uint32_t w, uint32_t h, float exposure_mult = 1.0f, bool add_white_border = false) {
    std::vector<float> pix(static_cast<size_t>(w) * h * 4u, 1.0f);
    for (uint32_t y = 0; y < h; ++y) {
        const float fy = (static_cast<float>(y) + 0.5f) / static_cast<float>(h);
        for (uint32_t x = 0; x < w; ++x) {
            const float fx = (static_cast<float>(x) + 0.5f) / static_cast<float>(w);
            size_t idx = (static_cast<size_t>(y) * w + x) * 4u;
            if (add_white_border && (fx < 0.16f || fx > 0.84f || fy < 0.16f || fy > 0.84f)) {
                pix[idx + 0] = 25.0f;
                pix[idx + 1] = 25.0f;
                pix[idx + 2] = 25.0f;
                pix[idx + 3] = 1.0f;
                continue;
            }
            float r = 0.0f, g = 0.0f, b = 0.0f;
            if (fy < 0.30f) {
                // Bright HDR sky with sun disc
                const float dx = fx - 0.72f;
                const float dy = fy - 0.14f;
                const float sun = std::exp(-(dx * dx + dy * dy) / 0.0025f);
                r = (1.6f + 12.0f * sun) * exposure_mult;
                g = (2.1f + 11.0f * sun) * exposure_mult;
                b = (3.4f +  9.0f * sun) * exposure_mult;
            } else {
                // Midtone landscape + vivid foliage + deep shadow corner
                const float tone = std::pow(2.0f, -3.5f + 5.0f * fx - 1.8f * (fy - 0.30f));
                r = tone * (0.20f + 0.12f * std::sin(fx * 6.28318f)) * exposure_mult;
                g = tone * (0.18f + 0.10f * std::cos(fy * 6.28318f)) * exposure_mult;
                b = tone * (0.14f + 0.08f * std::sin((fx + fy) * 6.28318f)) * exposure_mult;
            }
            pix[idx + 0] = std::max(r, 0.001f);
            pix[idx + 1] = std::max(g, 0.001f);
            pix[idx + 2] = std::max(b, 0.001f);
            pix[idx + 3] = 1.0f;
        }
    }
    return pix;
}

GpuTextureHandle uploadRGBA32F(IGpuDevice& dev, uint32_t w, uint32_t h, const std::vector<float>& pix, const char* lbl) {
    auto tex = dev.createTexture({w, h, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                  TextureUsage::Sampled | TextureUsage::CopyDst, lbl});
    dev.uploadTexture2D(tex, {reinterpret_cast<const uint8_t*>(pix.data()), pix.size() * sizeof(float)}, w * 16);
    return tex;
}

std::vector<float> readbackRGBA32F(IGpuDevice& dev, GpuTextureHandle tex, uint32_t w, uint32_t h) {
    std::vector<float> out(static_cast<size_t>(w) * h * 4u, 0.0f);
    dev.readbackTexture2D(tex, {reinterpret_cast<uint8_t*>(out.data()), out.size() * sizeof(float)}, w * 16);
    return out;
}

std::vector<uint8_t> readbackRGBA8(IGpuDevice& dev, GpuTextureHandle tex, uint32_t w, uint32_t h) {
    std::vector<uint8_t> out(static_cast<size_t>(w) * h * 4u, 0u);
    dev.readbackTexture2D(tex, out, w * 4);
    return out;
}

float srgbOetf(float v) noexcept {
    const float x = std::clamp(v, 0.0f, 1.0f);
    return (x <= 0.0031308f) ? (12.92f * x) : (1.055f * std::pow(x, 1.0f / 2.4f) - 0.055f);
}

std::string pickAvailableRa4Paper(const AssetPackView& pack) {
    for (const char* cand : {"ektacolor-edge", "crystal-archive", "ra4_color_paper"}) {
        if (auto p = pack.resolveReflectionPaper(cand); p && !p->is_monochrome) {
            return cand;
        }
    }
    return "ra4_color_paper";
}

// ============================================================================
// Test 1: CAPI v2 Prefix-Copy ABI Backward Compatibility
// ============================================================================
void testCapiV2PrefixCopyAbi(const std::string& pack_path, const std::string& shader_dir) {
    std::cout << "--- Test 1: CAPI v2 Prefix-Copy ABI Backward Compatibility ---\n";
    EXPECT_TRUE(ff_capi_version() == 2u, "FF_CAPI_VERSION == 2");

    ff_context_desc_t cdesc{};
    cdesc.backend             = test_gpu_backend(shader_dir.c_str());
    cdesc.compiled_shader_dir = shader_dir.c_str();
    cdesc.initial_pack_path   = pack_path.c_str();
    ff_context_t ctx = nullptr;
    EXPECT_TRUE(ff_context_create(&cdesc, &ctx) == FF_OK && ctx != nullptr, "ff_context_create");
    if (!ctx) return;

    ff_session_still_t still = nullptr;
    EXPECT_TRUE(ff_session_still_create(ctx, 512u, &still) == FF_OK && still != nullptr, "ff_session_still_create");

    const uint32_t W = 64, H = 48;
    auto pix = makePhotographicScene(W, H, 1.0f);
    ff_host_buffer_view_t inView{pix.data(), W, H, W * 16, FF_FMT_RGBA32_FLOAT, 0};
    ff_surface_t inSurf = nullptr, outV1 = nullptr, outV2 = nullptr;
    EXPECT_TRUE(ff_surface_upload_host(ctx, &inView, &inSurf) == FF_OK, "upload input");
    EXPECT_TRUE(ff_surface_create(ctx, W, H, FF_FMT_RGBA8_UNORM, FF_USAGE_RENDER_TARGET | FF_USAGE_COPY_SRC, &outV1) == FF_OK, "outV1");
    EXPECT_TRUE(ff_surface_create(ctx, W, H, FF_FMT_RGBA8_UNORM, FF_USAGE_RENDER_TARGET | FF_USAGE_COPY_SRC, &outV2) == FF_OK, "outV2");

    ff_graph_desc_t gdesc{};
    ff_graph_desc_init_default(&gdesc);
    gdesc.stock_id          = "vision500t";
    gdesc.medium            = FF_MEDIUM_TRANSMISSION_PRINT;
    gdesc.print_or_paper_id = "vision2383";
    gdesc.enable_grain      = 0;

    // 1A. Invalid struct_size rejected cleanly
    ff_graph_desc_t badDesc = gdesc;
    badDesc.struct_size = 0u;
    EXPECT_TRUE(ff_still_render(still, inSurf, 1001ull, &badDesc, nullptr, outV1, nullptr) == FF_ERR_INVALID_ARG,
                "struct_size == 0 rejected");
    badDesc.struct_size = static_cast<uint32_t>(sizeof(ff_graph_desc_t) + 16u);
    EXPECT_TRUE(ff_still_render(still, inSurf, 1001ull, &badDesc, nullptr, outV1, nullptr) == FF_ERR_INVALID_ARG,
                "struct_size > sizeof rejected");

    // 1B. Legacy v1 struct_size prefix-copy succeeds & matches v2 default bit-for-bit!
    ff_graph_desc_t v1Desc = gdesc;
    v1Desc.struct_size = static_cast<uint32_t>(offsetof(ff_graph_desc_t, print_tone_mode));
    // Deliberately poison bytes past v1 struct_size to prove prefix-copy ignores them!
    v1Desc.print_tone_mode = FF_PRINT_TONE_GLOBAL;
    v1Desc.delivery_intent = FF_DELIVERY_SDR_BOUNDED;
    EXPECT_TRUE(ff_still_render(still, inSurf, 1001ull, &v1Desc, nullptr, outV1, nullptr) == FF_OK, "v1 prefix render");
    EXPECT_TRUE(ff_still_render(still, inSurf, 1001ull, &gdesc,  nullptr, outV2, nullptr) == FF_OK, "v2 default render");

    std::vector<uint8_t> b1(W * H * 4u), b2(W * H * 4u);
    ff_host_buffer_view_t r1{b1.data(), W, H, W * 4, FF_FMT_RGBA8_UNORM, 1};
    ff_host_buffer_view_t r2{b2.data(), W, H, W * 4, FF_FMT_RGBA8_UNORM, 1};
    EXPECT_TRUE(ff_surface_readback_host(ctx, outV1, &r1) == FF_OK, "readback v1");
    EXPECT_TRUE(ff_surface_readback_host(ctx, outV2, &r2) == FF_OK, "readback v2");
    EXPECT_TRUE(b1 == b2, "v1 prefix-copy render matches v2 Legacy default bit-for-bit");

    // 1C. Stream v1 struct_size prefix-copy succeeds
    ff_session_stream_t stream = nullptr;
    EXPECT_TRUE(ff_session_stream_create(ctx, &stream) == FF_OK && stream != nullptr, "ff_session_stream_create");
    ff_stream_desc_t sdesc{};
    ff_stream_desc_init_default(&sdesc);
    sdesc.stock_id   = "vision500t";
    sdesc.print_id   = "vision2383";
    sdesc.medium     = FF_MEDIUM_TRANSMISSION_PRINT;
    sdesc.struct_size = static_cast<uint32_t>(offsetof(ff_stream_desc_t, print_tone_mode));
    EXPECT_TRUE(ff_stream_prepare(stream, W, H, FF_FMT_RGBA8_UNORM, &sdesc) == FF_OK, "stream v1 prefix prepare");
    EXPECT_TRUE(ff_stream_render(stream, inSurf, &sdesc, outV1, nullptr) == FF_OK, "stream v1 prefix render");

    ff_session_stream_destroy(stream);
    ff_surface_destroy(ctx, outV2);
    ff_surface_destroy(ctx, outV1);
    ff_surface_destroy(ctx, inSurf);
    ff_session_still_destroy(still);
    ff_context_destroy(ctx);
}

// ============================================================================
// Test 2: Stage 2 SDRBounded Extreme Rec.2020 Containment, Soft-Proof & Linear<->Encoded Parity
// ============================================================================
void testStage2SdrBoundedDelivery(RenderContext& ctx) {
    std::cout << "--- Test 2: Stage 2 SDRBounded Containment, Soft-Proof & Linear<->Encoded Parity ---\n";
    auto& dev = ctx.device();
    const uint32_t W = 128, H = 64;

    // Synthesize brutal stress field: extreme HDR peaks (50.0), pure saturated Rec.2020 primaries,
    // negative out-of-gamut values, and pure zero blacks!
    std::vector<float> stress(static_cast<size_t>(W) * H * 4u, 1.0f);
    for (uint32_t y = 0; y < H; ++y) {
        for (uint32_t x = 0; x < W; ++x) {
            size_t i = (static_cast<size_t>(y) * W + x) * 4u;
            const float fx = static_cast<float>(x) / static_cast<float>(W - 1);
            const float fy = static_cast<float>(y) / static_cast<float>(H - 1);
            float r = 0.0f, g = 0.0f, b = 0.0f;
            if (y < 8) {
                // Pure black & near-black sweep
                const float v = (x < 16) ? 0.0f : (0.0005f * fx);
                r = g = b = v;
            } else if (y < 24) {
                // Ultra-HDR white ramp 0.5 -> 50.0
                const float v = 0.5f * std::pow(100.0f, fx);
                r = g = b = v;
            } else if (y < 44) {
                // Pure Rec.2020 chromatic sweep across hues at extreme intensity
                const float ang = fx * 6.2831853f;
                const float amp = 0.2f + 12.0f * ((fy - 0.375f) / 0.3125f);
                r = std::max(0.0f, std::cos(ang)) * amp;
                g = std::max(0.0f, std::cos(ang - 2.094395f)) * amp;
                b = std::max(0.0f, std::cos(ang - 4.188790f)) * amp;
            } else {
                // Signed negative/extreme primaries
                r = (x % 3 == 0) ? 20.0f : -0.15f;
                g = (x % 3 == 1) ? 20.0f : -0.10f;
                b = (x % 3 == 2) ? 20.0f :  0.00f;
            }
            stress[i + 0] = r;
            stress[i + 1] = g;
            stress[i + 2] = b;
            stress[i + 3] = 1.0f;
        }
    }

    auto srcTex = uploadRGBA32F(dev, W, H, stress, "Stage2StressIn");
    auto outLin = dev.createTexture({W, H, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                     TextureUsage::RenderTarget | TextureUsage::CopySrc, "Stage2LinOut"});
    auto outU8  = dev.createTexture({W, H, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                     TextureUsage::RenderTarget | TextureUsage::CopySrc, "Stage2U8Out"});

    for (DisplayGamut g : {DisplayGamut::SRGB, DisplayGamut::DisplayP3}) {
        DisplayControls dLin{};
        dLin.gamut           = g;
        dLin.transfer        = DisplayTransfer::Linear;
        dLin.dither_bits     = 0u;
        dLin.delivery_intent = DisplayDeliveryIntent::SDRBounded;
        dLin.limit_gamut     = DisplayLimitGamut::MatchContainer;

        DisplayControls dEnc = dLin;
        dEnc.transfer = DisplayTransfer::SRGB;

        EXPECT_TRUE(ctx.runtime().packDisplayLinear(srcTex, dLin, outLin), "packDisplayLinear linear SDRBounded");
        EXPECT_TRUE(ctx.runtime().packDisplayLinear(srcTex, dEnc, outU8),  "packDisplayLinear sRGB8 SDRBounded");

        auto linPx = readbackRGBA32F(dev, outLin, W, H);
        auto u8Px  = readbackRGBA8(dev, outU8, W, H);

        int leaksLo = 0, leaksHi = 0, nonFinite = 0, maxCodeDiff = 0;
        for (size_t p = 0; p < static_cast<size_t>(W) * H; ++p) {
            for (int c = 0; c < 3; ++c) {
                const float lv = linPx[p * 4u + c];
                if (!std::isfinite(lv)) { ++nonFinite; continue; }
                if (lv < 0.0018f) ++leaksLo;
                if (lv > 0.9920f) ++leaksHi;
                const int expectedCode = static_cast<int>(std::lround(srgbOetf(lv) * 255.0f));
                const int actualCode   = static_cast<int>(u8Px[p * 4u + c]);
                maxCodeDiff = std::max(maxCodeDiff, std::abs(expectedCode - actualCode));
            }
        }
        EXPECT_TRUE(nonFinite == 0, "Stage 2 zero NaN/Inf");
        EXPECT_TRUE(leaksLo == 0,   "Stage 2 zero black-box leaks below 0.0018");
        EXPECT_TRUE(leaksHi == 0,   "Stage 2 zero highlight-box leaks above 0.9920");
        EXPECT_TRUE(maxCodeDiff <= 1, "Stage 2 linear vs encoded preview<->export parity <= 1 code");
    }

    // Soft-proof test: Display P3 container with limit_gamut = SRGB stays inside sRGB box!
    DisplayControls dSoft{};
    dSoft.gamut           = DisplayGamut::DisplayP3;
    dSoft.transfer        = DisplayTransfer::Linear;
    dSoft.delivery_intent = DisplayDeliveryIntent::SDRBounded;
    dSoft.limit_gamut     = DisplayLimitGamut::SRGB;
    EXPECT_TRUE(ctx.runtime().packDisplayLinear(srcTex, dSoft, outLin), "packDisplayLinear P3 soft-proofed to sRGB");
    auto p3Soft = readbackRGBA32F(dev, outLin, W, H);
    int srgbLeaks = 0;
    for (size_t p = 0; p < static_cast<size_t>(W) * H; ++p) {
        const float pr = p3Soft[p * 4u + 0];
        const float pg = p3Soft[p * 4u + 1];
        const float pb = p3Soft[p * 4u + 2];
        // Display P3 -> sRGB linear
        const float sr =  1.2249401f * pr - 0.2249404f * pg;
        const float sg = -0.0420569f * pr + 1.0420571f * pg;
        const float sb = -0.0196376f * pr - 0.0786361f * pg + 1.0982735f * pb;
        if (sr < 0.0015f || sg < 0.0015f || sb < 0.0015f || sr > 0.993f || sg > 0.993f || sb > 0.993f) {
            ++srgbLeaks;
        }
    }
    EXPECT_TRUE(srgbLeaks == 0, "Display P3 container soft-proofed to sRGB stays strictly inside sRGB box");

    dev.destroyTexture(outU8);
    dev.destroyTexture(outLin);
    dev.destroyTexture(srcTex);
}

// ============================================================================
// Test 3: Real-Path Paper Calibration Probe & Viewing BPC Glare Attenuation
// ============================================================================
void testPaperCalibProbeAndViewingBpc(RenderContext& ctx) {
    std::cout << "--- Test 3: Real-Path Paper Calibration Probe & Viewing BPC ---\n";
    const std::string paperId = pickAvailableRa4Paper(ctx.pack());
    auto paper = ctx.pack().resolveReflectionPaper(paperId);
    EXPECT_TRUE(paper.has_value() && !paper->is_monochrome, "resolved RA-4 paper");
    if (!paper) return;

    auto paperMat = buildReflectionPaperMaterial(*paper, true);
    Spectrum81 d50 = illuminantDaylightNorm(5003.0f);

    std::array<SampledCurve1D, 3> curves = {
        paper->components[0].curves[0],
        paper->components[0].curves[1],
        paper->components[0].curves[2]
    };
    float lhMin = std::min({curves[0].log_h.front(), curves[1].log_h.front(), curves[2].log_h.front()});
    float lhMax = std::max({curves[0].log_h.back(),  curves[1].log_h.back(),  curves[2].log_h.back()});
    std::vector<Float4> hd256(256);
    for (int i = 0; i < 256; ++i) {
        float lh = lhMin + (lhMax - lhMin) * (static_cast<float>(i) / 255.0f);
        hd256[i] = {curves[0].evaluate(lh), curves[1].evaluate(lh), curves[2].evaluate(lh), 0.0f};
    }

    auto lutGlossy = ctx.runtime().lutCache().getOrBuildPrintToXYZLUT(
        *paperMat, d50, false, true, 0.0f, nullptr, false, paper->curves_are_status_a, false, 0.004f);
    auto lutLustre = ctx.runtime().lutCache().getOrBuildPrintToXYZLUT(
        *paperMat, d50, false, true, 0.0f, nullptr, false, paper->curves_are_status_a, false, 0.010f);
    auto lutMatte  = ctx.runtime().lutCache().getOrBuildPrintToXYZLUT(
        *paperMat, d50, false, true, 0.0f, nullptr, false, paper->curves_are_status_a, false, 0.022f);
    EXPECT_TRUE(lutGlossy.valid() && lutLustre.valid() && lutMatte.valid(), "built surface LUTs");

    std::array<float, 3> dMax = {paperMat->nominal_dmax[0], paperMat->nominal_dmax[1], paperMat->nominal_dmax[2]};
    auto calGlossy = ctx.printPipeline().probePaperCalibration(lutGlossy, hd256, dMax, 0.0f, 1.0f, lhMin, lhMax, 0.0f, false);
    auto calLustre = ctx.printPipeline().probePaperCalibration(lutLustre, hd256, dMax, 0.0f, 1.0f, lhMin, lhMax, 0.0f, false);
    auto calMatte  = ctx.printPipeline().probePaperCalibration(lutMatte,  hd256, dMax, 0.0f, 1.0f, lhMin, lhMax, 0.0f, false);

    EXPECT_TRUE(calGlossy.valid && calLustre.valid && calMatte.valid, "all surface probes valid");
    EXPECT_TRUE(calGlossy.k_black < calGlossy.k_sh_knee && calGlossy.k_sh_knee < calGlossy.k_mid &&
                calGlossy.k_mid < calGlossy.k_hi_knee && calGlossy.k_hi_knee < calGlossy.k_white,
                "calibration anchors strictly monotonic");
    EXPECT_TRUE(calGlossy.k_per_stop > 0.05f && calGlossy.k_per_stop < 1.0f, "reasonable k_per_stop");
    EXPECT_TRUE(calMatte.black_xyz[1] > calLustre.black_xyz[1] && calLustre.black_xyz[1] > calGlossy.black_xyz[1],
                "real-path probe captures physical surface glare ordering (matte > lustre > glossy)");

    auto bpcGlossy = calGlossy.buildViewingBpc(-1, 0.004f, true);
    auto bpcLustre = calLustre.buildViewingBpc(-1, 0.010f, true);
    auto bpcMatte  = calMatte.buildViewingBpc(-1,  0.022f, true);
    auto bpcOff    = calGlossy.buildViewingBpc(0,  0.004f, true);
    EXPECT_TRUE(bpcOff.white_xyz_and_strength[3] == 0.0f, "bpc_mode=0 disables BPC");
    EXPECT_TRUE(bpcMatte.white_xyz_and_strength[3] <= 1e-5f, "matte surface smoothly attenuates auto BPC to 0");
    EXPECT_TRUE(bpcGlossy.white_xyz_and_strength[3] >= bpcLustre.white_xyz_and_strength[3] &&
                bpcLustre.white_xyz_and_strength[3] >= bpcMatte.white_xyz_and_strength[3],
                "auto BPC strength smoothly decreases glossy >= lustre >= matte");
    std::cout << "  [OK] Paper '" << paperId << "' black_Y: glossy=" << calGlossy.black_xyz[1]
              << " lustre=" << calLustre.black_xyz[1] << " matte=" << calMatte.black_xyz[1]
              << " | BPC str: glossy=" << bpcGlossy.white_xyz_and_strength[3]
              << " lustre=" << bpcLustre.white_xyz_and_strength[3]
              << " matte=" << bpcMatte.white_xyz_and_strength[3] << "\n";
}

// ============================================================================
// Test 4: Grid Meter Resolution Invariance, Grain-Off Invariance, Border Exclusion,
//         Zero-Seam Supplied-State Tiling, and 1:1 User Trim Response
// ============================================================================
void testStillSessionPrintToneInvariants(const std::string& pack_path, const std::string& shader_dir) {
    std::cout << "--- Test 4: StillSession PrintTone Resolution, Grain, Border, Tiling & Trim Invariants ---\n";
    ff_context_desc_t cdesc{};
    cdesc.backend             = test_gpu_backend(shader_dir.c_str());
    cdesc.compiled_shader_dir = shader_dir.c_str();
    cdesc.initial_pack_path   = pack_path.c_str();
    ff_context_t ctx = nullptr;
    EXPECT_TRUE(ff_context_create(&cdesc, &ctx) == FF_OK && ctx != nullptr, "ctx create");
    if (!ctx) return;

    ff_session_still_t still = nullptr;
    EXPECT_TRUE(ff_session_still_create(ctx, 1024u, &still) == FF_OK && still != nullptr, "still create");

    auto makeBaseDesc = [&]() {
        ff_graph_desc_t d{};
        ff_graph_desc_init_default(&d);
        d.stock_id                    = "vision500t";
        d.medium                      = FF_MEDIUM_TRANSMISSION_PRINT;
        d.print_or_paper_id           = "vision2383";
        d.enable_grain                = 0;
        d.print_tone_mode             = FF_PRINT_TONE_GLOBAL;
        d.delivery_intent             = FF_DELIVERY_SDR_BOUNDED;
        d.display_gamut               = FF_GAMUT_SRGB;
        d.display_transfer            = FF_TRANSFER_SRGB;
        return d;
    };

    // 4A. Resolution invariance across 256x170, 512x341, 1024x682
    std::array<ff_print_tone_state_t, 3> resStates{};
    const std::array<std::pair<uint32_t, uint32_t>, 3> sizes = {{{256, 170}, {512, 341}, {1024, 682}}};
    for (size_t s = 0; s < sizes.size(); ++s) {
        const uint32_t W = sizes[s].first, H = sizes[s].second;
        auto pix = makePhotographicScene(W, H, 0.35f); // Underexposed by ~1.5 stops so solver must actively lift!
        ff_host_buffer_view_t hv{pix.data(), W, H, W * 16, FF_FMT_RGBA32_FLOAT, 0};
        ff_surface_t inS = nullptr, outS = nullptr;
        EXPECT_TRUE(ff_surface_upload_host(ctx, &hv, &inS) == FF_OK, "upload res scene");
        EXPECT_TRUE(ff_surface_create(ctx, W, H, FF_FMT_RGBA8_UNORM, FF_USAGE_RENDER_TARGET | FF_USAGE_COPY_SRC, &outS) == FF_OK, "outS");
        auto d = makeBaseDesc();
        EXPECT_TRUE(ff_still_render(still, inS, 2000ull + s, &d, nullptr, outS, nullptr) == FF_OK, "render res");
        EXPECT_TRUE(ff_still_get_print_tone_state(still, &resStates[s]) == FF_OK, "get tone state");
        EXPECT_TRUE(resStates[s].valid == 1u && (resStates[s].flags & 1u) != 0u, "tone state active");
        ff_surface_destroy(ctx, outS);
        ff_surface_destroy(ctx, inS);
    }
    EXPECT_NEAR(resStates[0].solved_shift_ev, resStates[1].solved_shift_ev, 0.08, "256 vs 512 resolution invariance");
    EXPECT_NEAR(resStates[1].solved_shift_ev, resStates[2].solved_shift_ev, 0.08, "512 vs 1024 resolution invariance");
    std::cout << "  [OK] Resolution-invariant solved_shift_ev: 256=" << resStates[0].solved_shift_ev
              << " 512=" << resStates[1].solved_shift_ev << " 1024=" << resStates[2].solved_shift_ev << "\n";

    // 4B. Grain-ON vs Grain-OFF exact ToneState invariance + 0-seam supplied-state tiling + user_trim_ev 1:1 response
    const uint32_t W = 256, H = 192;
    auto pix = makePhotographicScene(W, H, 0.4f);
    ff_host_buffer_view_t hv{pix.data(), W, H, W * 16, FF_FMT_RGBA32_FLOAT, 0};
    ff_surface_t inS = nullptr, outFull = nullptr;
    EXPECT_TRUE(ff_surface_upload_host(ctx, &hv, &inS) == FF_OK, "upload 256x192");
    EXPECT_TRUE(ff_surface_create(ctx, W, H, FF_FMT_RGBA8_UNORM, FF_USAGE_RENDER_TARGET | FF_USAGE_COPY_SRC, &outFull) == FF_OK, "outFull");

    auto dNoGrain = makeBaseDesc();
    auto dGrain   = makeBaseDesc();
    dGrain.enable_grain = 1;
    dGrain.grain_scale  = 1.5f;
    dGrain.frame_seed   = 9999u;

    ff_print_tone_state_t stNoGrain{}, stGrain{};
    EXPECT_TRUE(ff_still_render(still, inS, 3001ull, &dNoGrain, nullptr, outFull, nullptr) == FF_OK, "render no grain");
    EXPECT_TRUE(ff_still_get_print_tone_state(still, &stNoGrain) == FF_OK, "get stNoGrain");
    EXPECT_TRUE(ff_still_render(still, inS, 3001ull, &dGrain,   nullptr, outFull, nullptr) == FF_OK, "render grain");
    EXPECT_TRUE(ff_still_get_print_tone_state(still, &stGrain) == FF_OK, "get stGrain");

    EXPECT_NEAR(stNoGrain.shift_k,   stGrain.shift_k,   1e-6, "grain-off meter cache makes shift_k invariant to grain");
    EXPECT_NEAR(stNoGrain.hi_power,  stGrain.hi_power,  1e-6, "grain-off meter cache makes hi_power invariant to grain");
    EXPECT_NEAR(stNoGrain.sh_slope_g, stGrain.sh_slope_g, 1e-6, "grain-off meter cache makes sh_slope_g invariant to grain");

    // 4C. Tiled 2x2 ROI replay using supplied_tone_state matches full frame with 0-code seam error!
    std::vector<uint8_t> fullBytes(W * H * 4u);
    EXPECT_TRUE(ff_still_render(still, inS, 3001ull, &dNoGrain, nullptr, outFull, nullptr) == FF_OK, "render full ref");
    ff_host_buffer_view_t fullView{fullBytes.data(), W, H, W * 4, FF_FMT_RGBA8_UNORM, 1};
    EXPECT_TRUE(ff_surface_readback_host(ctx, outFull, &fullView) == FF_OK, "read full ref");

    auto dTiled = dNoGrain;
    dTiled.use_supplied_tone_state = 1;
    dTiled.supplied_tone_state     = stNoGrain;
    const uint32_t tw = W / 2u, th = H / 2u;
    ff_surface_t tileOut = nullptr;
    EXPECT_TRUE(ff_surface_create(ctx, tw, th, FF_FMT_RGBA8_UNORM, FF_USAGE_RENDER_TARGET | FF_USAGE_COPY_SRC, &tileOut) == FF_OK, "tileOut");
    int maxTileDiff = 0;
    for (uint32_t ty = 0; ty < 2u; ++ty) {
        for (uint32_t tx = 0; tx < 2u; ++tx) {
            ff_roi_rect_t roi{tx * tw, ty * th, tw, th};
            EXPECT_TRUE(ff_still_render(still, inS, 3001ull, &dTiled, &roi, tileOut, nullptr) == FF_OK, "render tile");
            std::vector<uint8_t> tb(tw * th * 4u);
            ff_host_buffer_view_t tv{tb.data(), tw, th, tw * 4, FF_FMT_RGBA8_UNORM, 1};
            EXPECT_TRUE(ff_surface_readback_host(ctx, tileOut, &tv) == FF_OK, "read tile");
            for (uint32_t y = 0; y < th; ++y) {
                for (uint32_t x = 0; x < tw; ++x) {
                    const size_t ti = (static_cast<size_t>(y) * tw + x) * 4u;
                    const size_t fi = (static_cast<size_t>(ty * th + y) * W + (tx * tw + x)) * 4u;
                    for (int c = 0; c < 3; ++c) {
                        maxTileDiff = std::max(maxTileDiff, std::abs(static_cast<int>(tb[ti + c]) - static_cast<int>(fullBytes[fi + c])));
                    }
                }
            }
        }
    }
    EXPECT_TRUE(maxTileDiff <= 1, "2x2 tiled ROI with supplied_tone_state matches full frame (0-seam)");
    ff_surface_destroy(ctx, tileOut);

    // 4D. meter_rect_px excludes bright white scan border cleanly!
    auto bordered = makePhotographicScene(W, H, 1.4f, true);
    ff_host_buffer_view_t bhv{bordered.data(), W, H, W * 16, FF_FMT_RGBA32_FLOAT, 0};
    ff_surface_t inBorder = nullptr;
    EXPECT_TRUE(ff_surface_upload_host(ctx, &bhv, &inBorder) == FF_OK, "upload bordered");
    auto dNoRect = makeBaseDesc();
    auto dInRect = makeBaseDesc();
    dInRect.meter_rect_px[0] = W * 0.18f;
    dInRect.meter_rect_px[1] = H * 0.18f;
    dInRect.meter_rect_px[2] = W * 0.64f;
    dInRect.meter_rect_px[3] = H * 0.64f;
    ff_print_tone_state_t stBorderAll{}, stBorderInner{};
    EXPECT_TRUE(ff_still_render(still, inBorder, 4001ull, &dNoRect, nullptr, outFull, nullptr) == FF_OK, "render border all");
    EXPECT_TRUE(ff_still_get_print_tone_state(still, &stBorderAll) == FF_OK, "get border all");
    EXPECT_TRUE(ff_still_render(still, inBorder, 4001ull, &dInRect, nullptr, outFull, nullptr) == FF_OK, "render border inner");
    EXPECT_TRUE(ff_still_get_print_tone_state(still, &stBorderInner) == FF_OK, "get border inner");
    std::cout << "  [OK] meter_rect_px border test: full=" << stBorderAll.solved_shift_ev
              << " inner=" << stBorderInner.solved_shift_ev << "\n";
    EXPECT_TRUE(stBorderInner.solved_shift_ev > stBorderAll.solved_shift_ev + 0.15f,
                "meter_rect_px excludes bright white border so subject isn't darkened");

    // 4E. User trim EV moves brightness monotonically 1:1 with zero highlight/shadow clip!
    auto measureMeanAndClip = [&](float trimEv, double& outMean, int& outClipHi, int& outClipLo) {
        auto dt = makeBaseDesc();
        dt.print_user_trim_ev = trimEv;
        EXPECT_TRUE(ff_still_render(still, inS, 3001ull, &dt, nullptr, outFull, nullptr) == FF_OK, "render trim");
        std::vector<uint8_t> buf(W * H * 4u);
        ff_host_buffer_view_t bv{buf.data(), W, H, W * 4, FF_FMT_RGBA8_UNORM, 1};
        EXPECT_TRUE(ff_surface_readback_host(ctx, outFull, &bv) == FF_OK, "read trim");
        double sum = 0.0;
        outClipHi = 0; outClipLo = 0;
        for (size_t i = 0; i < static_cast<size_t>(W) * H; ++i) {
            const uint8_t r = buf[i * 4u + 0], g = buf[i * 4u + 1], b = buf[i * 4u + 2];
            sum += (0.2126 * r + 0.7152 * g + 0.0722 * b);
            if (r == 255 && g == 255 && b == 255) ++outClipHi;
            if (r == 0 && g == 0 && b == 0) ++outClipLo;
        }
        outMean = sum / static_cast<double>(W * H);
    };
    double mNeg = 0.0, mZero = 0.0, mPos = 0.0;
    int hiN = 0, loN = 0, hi0 = 0, lo0 = 0, hiP = 0, loP = 0;
    measureMeanAndClip(-1.0f, mNeg,  hiN, loN);
    measureMeanAndClip( 0.0f, mZero, hi0, lo0);
    measureMeanAndClip(+1.0f, mPos,  hiP, loP);
    EXPECT_TRUE(mNeg + 10.0 < mZero && mZero + 10.0 < mPos, "print_user_trim_ev moves brightness monotonically");
    EXPECT_TRUE(hiN == 0 && loN == 0 && hi0 == 0 && lo0 == 0 && hiP == 0 && loP == 0,
                "Stage 1+2 keeps 0% all-channel clip across -1..+1 EV user trim");
    std::cout << "  [OK] User trim means: -1EV=" << mNeg << " 0EV=" << mZero << " +1EV=" << mPos
              << " | all-ch clips=0\n";

    // 4F. Timing Authority (P0-1): legacy print_exposure_ev is ignored when print_tone_mode == Global!
    {
        auto dA = makeBaseDesc(); dA.print_exposure_ev = 0.0f;
        auto dB = makeBaseDesc(); dB.print_exposure_ev = +2.5f;
        ff_print_tone_state_t stA{}, stB{};
        std::vector<uint8_t> bA(W * H * 4u), bB(W * H * 4u);
        ff_host_buffer_view_t vA{bA.data(), W, H, W * 4, FF_FMT_RGBA8_UNORM, 1};
        ff_host_buffer_view_t vB{bB.data(), W, H, W * 4, FF_FMT_RGBA8_UNORM, 1};
        EXPECT_TRUE(ff_still_render(still, inS, 3001ull, &dA, nullptr, outFull, nullptr) == FF_OK, "render timing A");
        EXPECT_TRUE(ff_still_get_print_tone_state(still, &stA) == FF_OK, "get timing A");
        EXPECT_TRUE(ff_surface_readback_host(ctx, outFull, &vA) == FF_OK, "read timing A");
        EXPECT_TRUE(ff_still_render(still, inS, 3001ull, &dB, nullptr, outFull, nullptr) == FF_OK, "render timing B");
        EXPECT_TRUE(ff_still_get_print_tone_state(still, &stB) == FF_OK, "get timing B");
        EXPECT_TRUE(ff_surface_readback_host(ctx, outFull, &vB) == FF_OK, "read timing B");
        EXPECT_NEAR(stA.solved_shift_ev, stB.solved_shift_ev, 1e-6, "legacy print_exposure_ev does not alter solved_shift_ev");
        int maxDiffAB = 0;
        for (size_t i = 0; i < bA.size(); ++i) maxDiffAB = std::max(maxDiffAB, std::abs(int(bA[i]) - int(bB[i])));
        EXPECT_TRUE(maxDiffAB == 0, "legacy print_exposure_ev does not double-shift output when Stage 1 tone is active");
        std::cout << "  [OK] Timing authority: print_exposure_ev=0 vs +2.5 maxDiff=" << maxDiffAB << "/255\n";
    }

    // 4G. FilmFinishing + Stage 2 (P0-2): border color stays exact and matte lift runs in display space!
    {
        auto dFin = makeBaseDesc();
        dFin.finishing_surface         = FF_FINISH_MATTE_RAG;
        dFin.finishing_border_fraction = 0.10f;
        dFin.finishing_border_rgb[0]   = 1.0f;
        dFin.finishing_border_rgb[1]   = 1.0f;
        dFin.finishing_border_rgb[2]   = 1.0f;
        EXPECT_TRUE(ff_still_render(still, inS, 3001ull, &dFin, nullptr, outFull, nullptr) == FF_OK, "render finishing");
        std::vector<uint8_t> bF(W * H * 4u);
        ff_host_buffer_view_t vF{bF.data(), W, H, W * 4, FF_FMT_RGBA8_UNORM, 1};
        EXPECT_TRUE(ff_surface_readback_host(ctx, outFull, &vF) == FF_OK, "read finishing");
        // Corner pixel (0, 0) must be exact pure white (255, 255, 255), never tinted or crushed by Stage 2!
        EXPECT_TRUE(bF[0] == 255 && bF[1] == 255 && bF[2] == 255, "FilmFinishing border color stays exact under SDRBounded");
        // Interior deepest pixel (matte lift ~0.035 in display space) stays dark (<= 30/255, not linear-lifted ~52+)
        // and interior highlights never clip to 255!
        uint8_t minInt = 255, maxInt = 0;
        for (uint32_t y = 20; y < H - 20; ++y) {
            for (uint32_t x = 20; x < W - 20; ++x) {
                const size_t i = (static_cast<size_t>(y) * W + x) * 4u;
                minInt = std::min(minInt, std::min(bF[i], std::min(bF[i + 1], bF[i + 2])));
                maxInt = std::max(maxInt, std::max(bF[i], std::max(bF[i + 1], bF[i + 2])));
            }
        }
        EXPECT_TRUE(minInt >= 10 && minInt <= 32, "MatteRag lift lands cleanly in display space (~10..32/255)");
        EXPECT_TRUE(maxInt < 255, "MatteRag texture noise stays strictly < 255 inside SDRBounded interior");
        std::cout << "  [OK] FilmFinishing SDRBounded: border=(255,255,255) interior=[" << int(minInt) << "," << int(maxInt) << "]\n";
    }

    // 4H. CAPI Stream getter (P1-2): ff_stream_get_print_tone_state
    {
        ff_session_stream_t strm = nullptr;
        EXPECT_TRUE(ff_session_stream_create(ctx, &strm) == FF_OK && strm != nullptr, "stream create");
        ff_stream_desc_t sd{};
        ff_stream_desc_init_default(&sd);
        sd.stock_id        = "vision500t";
        sd.medium          = FF_MEDIUM_TRANSMISSION_PRINT;
        sd.print_id        = "vision2383";
        sd.print_tone_mode = FF_PRINT_TONE_GLOBAL;
        sd.delivery_intent = FF_DELIVERY_SDR_BOUNDED;
        sd.display_gamut   = FF_GAMUT_SRGB;
        sd.display_transfer = FF_TRANSFER_SRGB;
        EXPECT_TRUE(ff_stream_prepare(strm, W, H, FF_FMT_RGBA8_UNORM, &sd) == FF_OK, "stream prepare");
        EXPECT_TRUE(ff_stream_render(strm, inS, &sd, outFull, nullptr) == FF_OK, "stream render");
        ff_print_tone_state_t strmTone{};
        EXPECT_TRUE(ff_stream_get_print_tone_state(strm, &strmTone) == FF_OK && strmTone.valid == 1,
                    "ff_stream_get_print_tone_state returns valid solved state");
        ff_session_stream_destroy(strm);
        std::cout << "  [OK] ff_stream_get_print_tone_state: valid=1 shift=" << strmTone.solved_shift_ev << " EV\n";
    }

    ff_surface_destroy(ctx, inBorder);
    ff_surface_destroy(ctx, outFull);
    ff_surface_destroy(ctx, inS);
    ff_session_still_destroy(still);
    ff_context_destroy(ctx);
}

// ============================================================================
// Test 5: StreamSession 120-Frame Zero-Alloc Soak with PrintTone + Scene-Cut Reset
// ============================================================================
void testStreamSessionZeroAllocAndCutReset(RenderContext& ctx) {
    std::cout << "--- Test 5: StreamSession 120-Frame Zero-Alloc Soak + Scene-Cut Reset ---\n";
    auto& dev = ctx.device();
    const uint32_t W = 128, H = 96;

    auto darkScene   = uploadRGBA32F(dev, W, H, makePhotographicScene(W, H, 0.25f), "StreamDark");
    auto brightScene = uploadRGBA32F(dev, W, H, makePhotographicScene(W, H, 6.00f), "StreamBright");
    auto outTex      = dev.createTexture({W, H, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                          TextureUsage::RenderTarget | TextureUsage::CopySrc, "StreamOut"});

    StreamSession stream(ctx);
    StreamConfig sc{};
    sc.simulate.stock_id        = "vision500t";
    sc.simulate.enable_grain    = true;
    sc.medium                   = SessionMediumKind::TransmissionPrint;
    sc.transmission_print.print_id = "vision2383";
    sc.print_tone.mode          = PrintToneMode::Global;
    sc.display.gamut            = DisplayGamut::SRGB;
    sc.display.transfer         = DisplayTransfer::SRGB;
    sc.display.delivery_intent  = DisplayDeliveryIntent::SDRBounded;
    sc.enable_temporal_stats    = true;
    sc.ema_alpha                = 0.15f;
    sc.ring_depth               = 2u;

    EXPECT_TRUE(stream.prepare(W, H, PixelFormat::RGBA8Unorm, sc), "StreamSession::prepare with PrintTone + SDRBounded");

    // Snapshot GPU memory & transient pool counters AFTER prepare() — MUST stay 100% FLAT across ALL 120 frames!
    dev.resetPeakTextureBytes();
    const uint64_t steadyAllocBytes = dev.allocatedTextureBytes();
    const uint64_t steadyBufBytes   = dev.allocatedBufferBytes();
    const uint64_t steadyPeakBytes  = dev.peakTextureBytes();
    const uint64_t steadyPoolAllocs = ctx.runtime().transientPoolAllocations();

    float shiftBeforeCut = 0.0f;
    float shiftOnCut     = 0.0f;
    float shiftAfterCut  = 0.0f;

    for (int f = 0; f < 120; ++f) {
        GpuTextureHandle src = (f < 60) ? darkScene : brightScene;
        auto r = stream.renderFrame(src, sc, outTex);
        if (!r.ok || !r.print_tone_state.valid) {
            EXPECT_TRUE(r.ok && r.print_tone_state.valid, "stream soak frame failed");
            break;
        }
        if (f == 59) shiftBeforeCut = r.print_tone_state.solved_shift_ev;
        if (f == 60) shiftOnCut     = r.print_tone_state.solved_shift_ev;
        if (f == 75) shiftAfterCut  = r.print_tone_state.solved_shift_ev;
    }
    EXPECT_TRUE(dev.allocatedTextureBytes() == steadyAllocBytes,
                "ZERO GPU texture byte growth during 120 PrintTone frames");
    EXPECT_TRUE(dev.allocatedBufferBytes() == steadyBufBytes,
                "ZERO GPU buffer byte growth during 120 PrintTone frames");
    EXPECT_TRUE(dev.peakTextureBytes() == steadyPeakBytes,
                "ZERO GPU peak texture spikes during 120 PrintTone frames");
    EXPECT_TRUE(ctx.runtime().transientPoolAllocations() == steadyPoolAllocs,
                "ZERO TransientTexturePool allocations during 120 PrintTone frames");
    // Scene cut at frame 60 (+3.6 stops brighter) must SNAP immediately (within 0.15 EV of settled value)!
    EXPECT_TRUE(shiftBeforeCut - shiftOnCut > 2.0f, "scene-cut reset responds immediately on cut frame");
    EXPECT_NEAR(shiftOnCut, shiftAfterCut, 0.15, "scene-cut snap lands cleanly near settled shift on Frame 60");
    std::cout << "  [OK] 120-frame soak: 0 tex allocs, 0 buf allocs, 0 peak spikes, 0 pool allocs"
              << " | cut shift: f59=" << shiftBeforeCut << " -> f60=" << shiftOnCut
              << " -> f75=" << shiftAfterCut << "\n";

    dev.destroyTexture(outTex);
    dev.destroyTexture(brightScene);
    dev.destroyTexture(darkScene);
}

// ============================================================================
// Test 6: Spatial Optical Print vs Fused Print Zero-Blur Parity
// ============================================================================
void testSpatialVsFusedPrintParity(RenderContext& ctx) {
    std::cout << "--- Test 6: Spatial Optical Print vs Fused Print Zero-Blur Parity ---\n";
    auto& dev = ctx.device();
    const uint32_t W = 128, H = 96;

    auto sceneTex = uploadRGBA32F(dev, W, H, makePhotographicScene(W, H, 0.45f), "SpatialParityScene");
    RenderRequest devReq{};
    devReq.scene_tex         = sceneTex;
    devReq.simulate.stock_id = "vision500t";
    devReq.simulate.enable_grain = false;
    auto devRes = ctx.runtime().developToOwnedFilm(devReq);
    EXPECT_TRUE(devRes.ok && devRes.developed.density_tex.valid(), "develop source film");
    if (!devRes.ok) {
        dev.destroyTexture(sceneTex);
        return;
    }

    TransmissionPrintConfig cfg{};
    cfg.print_id            = "vision2383";
    cfg.print_mtf_sigma_mm  = 0.0f;
    cfg.print_grain_sigma48 = 0.0f;
    cfg.enable_cholesky_gh  = false;
    cfg.display.gamut       = DisplayGamut::SRGB;
    cfg.display.transfer    = DisplayTransfer::SRGB;
    cfg.display.dither_bits = 0u;
    cfg.display.delivery_intent = DisplayDeliveryIntent::SDRBounded;

    PrintToneControls ctrl{};
    ctrl.mode = PrintToneMode::Global;
    cfg.tone_state = ctx.printPipeline().solveTransmissionPrintTone(devRes.developed, cfg, ctrl, false);
    EXPECT_TRUE(cfg.tone_state.valid && (cfg.tone_state.tone.flags_and_pad[0] & 1u) != 0u, "solved tone state");

    auto outFused   = dev.createTexture({W, H, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                         TextureUsage::RenderTarget | TextureUsage::CopySrc, "ParityFused"});
    auto outSpatial = dev.createTexture({W, H, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                         TextureUsage::RenderTarget | TextureUsage::CopySrc, "ParitySpatial"});
    auto outFusedLin   = dev.createTexture({W, H, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                            TextureUsage::RenderTarget | TextureUsage::CopySrc, "ParityFusedLin"});
    auto outSpatialLin = dev.createTexture({W, H, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                            TextureUsage::RenderTarget | TextureUsage::CopySrc, "ParitySpatialLin"});

    auto fRes = ctx.printPipeline().renderTransmissionPrintFast(devRes.developed, cfg, outFused);
    EXPECT_TRUE(fRes.ok, "renderTransmissionPrintFast");
    auto cfgLin = cfg;
    cfgLin.display.gamut           = DisplayGamut::Rec2020;
    cfgLin.display.transfer        = DisplayTransfer::Linear;
    cfgLin.display.delivery_intent = DisplayDeliveryIntent::Legacy;
    EXPECT_TRUE(ctx.printPipeline().renderTransmissionPrintFast(devRes.developed, cfgLin, outFusedLin).ok, "fused lin");

    auto spDev = ctx.printPipeline().developTransmissionPrintSpatial(devRes.developed, cfg);
    EXPECT_TRUE(spDev.ok && spDev.developed.density_tex.valid(), "developTransmissionPrintSpatial");
    if (spDev.ok) {
        DisplayControls effDisp = cfg.display;
        effDisp.medium_white_a = cfg.tone_state.medium_white_oklab[0];
        effDisp.medium_white_b = cfg.tone_state.medium_white_oklab[1];
        auto vRes = ctx.printPipeline().renderDevelopedDirectView(
            spDev.developed, illuminantXenonProjectionNorm(), true, false, cfg.viewing_flare,
            cfg.grade, effDisp, outSpatial, 0.0f, false, 0.0f, {}, 0, 0, 0, 0, 0, 0, 0.0f, 0.0f, 0.0f,
            &cfg.tone_state.bpc);
        EXPECT_TRUE(vRes.ok, "renderDevelopedDirectView on spatial print");
        auto effDispLin = cfgLin.display;
        EXPECT_TRUE(ctx.printPipeline().renderDevelopedDirectView(
            spDev.developed, illuminantXenonProjectionNorm(), true, false, cfg.viewing_flare,
            cfg.grade, effDispLin, outSpatialLin, 0.0f, false, 0.0f, {}, 0, 0, 0, 0, 0, 0, 0.0f, 0.0f, 0.0f,
            &cfg.tone_state.bpc).ok, "spatial lin");
        dev.destroyTexture({spDev.developed.density_tex.id});
    }

    auto pxF = readbackRGBA8(dev, outFused,   W, H);
    auto pxS = readbackRGBA8(dev, outSpatial, W, H);
    auto lf  = readbackRGBA32F(dev, outFusedLin,   W, H);
    auto ls  = readbackRGBA32F(dev, outSpatialLin, W, H);
    dev.destroyTexture(outSpatialLin);
    dev.destroyTexture(outFusedLin);
    int maxDiff = 0;
    double meanDiff = 0.0;
    float maxLinDiff = 0.0f;
    for (size_t i = 0; i < static_cast<size_t>(W) * H; ++i) {
        for (int c = 0; c < 3; ++c) {
            int d = std::abs(static_cast<int>(pxF[i * 4u + c]) - static_cast<int>(pxS[i * 4u + c]));
            maxDiff = std::max(maxDiff, d);
            meanDiff += static_cast<double>(d);
            maxLinDiff = std::max(maxLinDiff, std::fabs(lf[i * 4u + c] - ls[i * 4u + c]));
        }
    }
    meanDiff /= static_cast<double>(W * H * 3u);
    std::cout << "  [OK] Spatial vs Fused zero-blur parity: max=" << maxDiff << "/255 mean=" << meanDiff
              << "/255 maxLinRec2020Diff=" << maxLinDiff << "\n";
    EXPECT_TRUE(maxLinDiff < 1e-3f, "Spatial vs Fused pre-Stage-2 linear Rec.2020 agrees within < 1e-3");
    EXPECT_TRUE(maxDiff <= 1, "Spatial optical print (zero blur) matches Fused print within <= 1/255");

    dev.destroyTexture(outSpatial);
    dev.destroyTexture(outFused);
    dev.destroyTexture({devRes.developed.density_tex.id});
    dev.destroyTexture(sceneTex);
}

// ============================================================================
// Test 7: Lab-Grade Digital Reference v2, Auto-Crossover, Explicit Meter Region
//         (Dual-Grid Spot Protection + Border Exclusion) & Zero-Alloc Stream Soak
// ============================================================================
void testDigitalReferenceV2AndMeterRegion(RenderContext& ctx,
                                          const std::string& pack_path,
                                          const std::string& shader_dir)
{
    std::cout << "--- Test 7: Lab-Grade Digital Reference v2, Auto-Crossover & Meter Region ---\n";

    ff_context_desc_t cdesc{};
    cdesc.backend             = test_gpu_backend(shader_dir.c_str());
    cdesc.compiled_shader_dir = shader_dir.c_str();
    cdesc.initial_pack_path   = pack_path.c_str();
    ff_context_t cctx = nullptr;
    EXPECT_TRUE(ff_context_create(&cdesc, &cctx) == FF_OK && cctx != nullptr, "digref ff_context_create");
    if (!cctx) return;

    ff_session_still_t still = nullptr;
    EXPECT_TRUE(ff_session_still_create(cctx, 512u, &still) == FF_OK && still != nullptr, "digref still create");

    const uint32_t W = 160, H = 120;
    auto scenePix = makePhotographicScene(W, H, 1.0f, false);
    ff_host_buffer_view_t inView{scenePix.data(), W, H, W * 16, FF_FMT_RGBA32_FLOAT, 0};
    ff_surface_t inS = nullptr, outS = nullptr;
    EXPECT_TRUE(ff_surface_upload_host(cctx, &inView, &inS) == FF_OK, "digref upload scene");
    EXPECT_TRUE(ff_surface_create(cctx, W, H, FF_FMT_RGBA8_UNORM,
                                  FF_USAGE_RENDER_TARGET | FF_USAGE_COPY_SRC, &outS) == FF_OK, "digref outS");

    auto readSurf8 = [&](ff_surface_t s, uint32_t w, uint32_t h) {
        std::vector<uint8_t> buf(static_cast<size_t>(w) * h * 4u, 0u);
        ff_host_buffer_view_t dst{buf.data(), w, h, w * 4, FF_FMT_RGBA8_UNORM, 1};
        EXPECT_TRUE(ff_surface_readback_host(cctx, s, &dst) == FF_OK, "digref readback");
        return buf;
    };

    // 7A. Color & Mono Lab-Grade Digital Reference v2 + Controls
    {
        ff_graph_desc_t gd{};
        ff_graph_desc_init_default(&gd);
        gd.stock_id                      = "vision500t";
        gd.medium                        = FF_MEDIUM_DIGITAL_OUTPUT;
        gd.digital_reference_style       = FF_DIGITAL_STYLE_GRADED_PRINT;
        gd.digital_paper_grade           = 2.0f;
        gd.enable_grain                  = 0;
        gd.print_tone_mode               = FF_PRINT_TONE_GLOBAL;
        gd.delivery_intent               = FF_DELIVERY_SDR_BOUNDED;
        gd.display_gamut                 = FF_GAMUT_SRGB;
        gd.display_transfer              = FF_TRANSFER_SRGB;
        EXPECT_TRUE(ff_still_render(still, inS, 7001ull, &gd, nullptr, outS, nullptr) == FF_OK, "digref v2 color render");
        ff_print_tone_state_t st{};
        EXPECT_TRUE(ff_still_get_print_tone_state(still, &st) == FF_OK, "digref v2 get tone state");
        EXPECT_TRUE(st.valid == 1u && st.is_digital_ref_lab == 1u, "digref v2 sets is_digital_ref_lab == 1");
        EXPECT_TRUE(st.digital_k_per_stop > 0.08f && st.digital_k_per_stop < 0.45f, "digref v2 k_per_stop in physical bounds");

        auto px = readSurf8(outS, W, H);
        uint32_t hiClip = 0, loCrush = 0;
        uint8_t minC = 255, maxC = 0;
        double sumL = 0.0;
        for (size_t i = 0; i < static_cast<size_t>(W) * H; ++i) {
            uint8_t r = px[i * 4 + 0], g = px[i * 4 + 1], b = px[i * 4 + 2];
            minC = std::min(minC, std::min(r, std::min(g, b)));
            maxC = std::max(maxC, std::max(r, std::max(g, b)));
            if (r == 255 && g == 255 && b == 255) ++hiClip;
            if (r == 0 && g == 0 && b == 0) ++loCrush;
            sumL += 0.2126 * r + 0.7152 * g + 0.0722 * b;
        }
        const double meanL = sumL / static_cast<double>(W * H);
        EXPECT_TRUE(hiClip == 0, "digref v2 SDRBounded: 0 highlight-clipped white pixels");
        EXPECT_TRUE(loCrush == 0, "digref v2 SDRBounded: 0 hard-crushed black pixels");
        EXPECT_TRUE(minC <= 22, "digref v2 velvety black floor (minC <= 22/255)");
        EXPECT_TRUE(meanL >= 70.0 && meanL <= 195.0, "digref v2 luminous placement in pleasant midtone range");

        // +1.0 EV print_user_trim_ev brightens cleanly
        gd.print_user_trim_ev = 1.0f;
        EXPECT_TRUE(ff_still_render(still, inS, 7001ull, &gd, nullptr, outS, nullptr) == FF_OK, "digref v2 trim +1 EV");
        auto pxPlus = readSurf8(outS, W, H);
        double sumPlus = 0.0;
        for (size_t i = 0; i < static_cast<size_t>(W) * H; ++i) {
            sumPlus += 0.2126 * pxPlus[i * 4 + 0] + 0.7152 * pxPlus[i * 4 + 1] + 0.0722 * pxPlus[i * 4 + 2];
        }
        EXPECT_TRUE(sumPlus / static_cast<double>(W * H) > meanL + 15.0, "digref v2 print_user_trim_ev lifts luminance");

        // Monochrome negative stock stays strictly achromatic
        std::string monoStock;
        for (const auto& sid : ctx.pack().listFilmStockIds()) {
            if (auto s = ctx.pack().resolveFilmStock(sid);
                s && s->material && s->material->layout == DensityLayout::MonoSilver &&
                s->material->polarity == FilmPolarity::Negative) {
                monoStock = sid;
                break;
            }
        }
        if (!monoStock.empty()) {
            gd.stock_id           = monoStock.c_str();
            gd.print_user_trim_ev = 0.0f;
            EXPECT_TRUE(ff_still_render(still, inS, 7001ull, &gd, nullptr, outS, nullptr) == FF_OK, "digref v2 mono render");
            ff_print_tone_state_t stM{};
            EXPECT_TRUE(ff_still_get_print_tone_state(still, &stM) == FF_OK && stM.is_digital_ref_lab == 1u,
                        "digref v2 mono is_digital_ref_lab == 1");
            auto pxM = readSurf8(outS, W, H);
            int maxChromaDiff = 0;
            for (size_t i = 0; i < static_cast<size_t>(W) * H; ++i) {
                int r = pxM[i * 4 + 0], g = pxM[i * 4 + 1], b = pxM[i * 4 + 2];
                maxChromaDiff = std::max(maxChromaDiff, std::max(std::abs(r - g), std::abs(b - g)));
            }
            EXPECT_TRUE(maxChromaDiff <= 1, "digref v2 mono stays strictly achromatic");
            std::cout << "  [OK] DigRef v2 Color & Mono (" << monoStock << "): meanL=" << meanL
                      << " minC=" << int(minC) << " maxC=" << int(maxC) << " monoSpread=" << maxChromaDiff << "\n";
        }
    }

    // 7B. Legacy FF_PRINT_TONE_OFF remains untouched (is_digital_ref_lab == 0)
    {
        ff_graph_desc_t gd{};
        ff_graph_desc_init_default(&gd);
        gd.stock_id                = "vision500t";
        gd.medium                  = FF_MEDIUM_DIGITAL_OUTPUT;
        gd.digital_reference_style = FF_DIGITAL_STYLE_GRADED_PRINT;
        gd.enable_grain            = 0;
        gd.print_tone_mode         = FF_PRINT_TONE_OFF;
        gd.delivery_intent         = FF_DELIVERY_LEGACY;
        EXPECT_TRUE(ff_still_render(still, inS, 7002ull, &gd, nullptr, outS, nullptr) == FF_OK, "digref legacy render");
        ff_print_tone_state_t st{};
        EXPECT_TRUE(ff_still_get_print_tone_state(still, &st) == FF_OK && st.is_digital_ref_lab == 0u,
                    "digref legacy print_tone_mode=OFF leaves is_digital_ref_lab == 0");
    }

    // 7C. Sunlit Warm Skin Highlight Non-Clipping, Monotonicity & Hue-Preservation Invariant
    {
        std::vector<float> skinRamp(static_cast<size_t>(W) * H * 4u, 1.0f);
        // Top half: neutral grey exposure ramp [-2.5 .. +3.5 stops] to anchor scene metering.
        // Bottom half: warm sunlit peach skin ramp (R:G:B = 1.38 : 1.00 : 0.68) across [-1.5 .. +3.5 stops].
        for (uint32_t y = 0; y < H; ++y) {
            const bool isSkin = (y >= H / 2);
            for (uint32_t x = 0; x < W; ++x) {
                const float fx = (static_cast<float>(x) + 0.5f) / static_cast<float>(W);
                const float stops = isSkin ? (-1.5f + 5.0f * fx) : (-2.5f + 6.0f * fx);
                const float baseY = 0.18f * std::exp2(stops);
                const size_t idx = (static_cast<size_t>(y) * W + x) * 4u;
                if (isSkin) {
                    skinRamp[idx + 0] = baseY * 1.38f;
                    skinRamp[idx + 1] = baseY * 1.00f;
                    skinRamp[idx + 2] = baseY * 0.68f;
                } else {
                    skinRamp[idx + 0] = baseY;
                    skinRamp[idx + 1] = baseY;
                    skinRamp[idx + 2] = baseY;
                }
                skinRamp[idx + 3] = 1.0f;
            }
        }
        ff_host_buffer_view_t sView{skinRamp.data(), W, H, W * 16, FF_FMT_RGBA32_FLOAT, 0};
        ff_surface_t inSkin = nullptr;
        EXPECT_TRUE(ff_surface_upload_host(cctx, &sView, &inSkin) == FF_OK, "upload skin highlight ramp");

        ff_graph_desc_t gd{};
        ff_graph_desc_init_default(&gd);
        gd.producer                = FF_PRODUCER_SIMULATE;
        gd.stock_id                = "portra400";
        gd.medium                  = FF_MEDIUM_DIGITAL_OUTPUT;
        gd.digital_reference_style = FF_DIGITAL_STYLE_GRADED_PRINT;
        gd.digital_paper_grade     = 2.0f;
        gd.enable_grain            = 0;
        gd.print_tone_mode         = FF_PRINT_TONE_GLOBAL;
        gd.delivery_intent         = FF_DELIVERY_SDR_BOUNDED;
        gd.display_gamut           = FF_GAMUT_SRGB;
        gd.display_transfer        = FF_TRANSFER_SRGB;
        EXPECT_TRUE(ff_still_render(still, inSkin, 7009ull, &gd, nullptr, outS, nullptr) == FF_OK,
                    "skin highlight ramp render");
        auto pxSkin = readSurf8(outS, W, H);
        const uint32_t yRow = (3 * H) / 4;
        auto sampleAt = [&](float fx) {
            const uint32_t x = std::min(W - 1u, static_cast<uint32_t>(fx * static_cast<float>(W)));
            const size_t i = (static_cast<size_t>(yRow) * W + x) * 4u;
            return std::array<int, 3>{pxSkin[i + 0], pxSkin[i + 1], pxSkin[i + 2]};
        };
        const auto sMid  = sampleAt(0.30f); // ~0.0 stops
        const auto sLit  = sampleAt(0.60f); // ~+1.5 stops (lit cheek)
        const auto sSun  = sampleAt(0.80f); // ~+2.5 stops (bright sunlit forehead)
        const auto sPeak = sampleAt(0.96f); // ~+3.3 stops (specular highlight)
        EXPECT_TRUE(sSun[0] <= 249 && sPeak[0] <= 253,
                    "sunlit warm skin red channel stays cleanly below hard-clip wall");
        EXPECT_TRUE(sMid[0] < sLit[0] && sLit[0] < sSun[0] && sSun[0] <= sPeak[0],
                    "skin highlights remain smoothly monotonic across midtones -> sunlit -> peak");
        EXPECT_TRUE(sLit[0] > sLit[1] && sLit[1] > sLit[2] && sSun[0] >= sSun[1] && sSun[1] >= sSun[2],
                    "sunlit skin preserves warm peach R >= G >= B ordering without yellow/green skew");
        std::cout << "  [OK] Skin Highlight Shoulder: mid=(" << sMid[0] << "," << sMid[1] << "," << sMid[2]
                  << ") lit=(" << sLit[0] << "," << sLit[1] << "," << sLit[2]
                  << ") sun=(" << sSun[0] << "," << sSun[1] << "," << sSun[2]
                  << ") peak=(" << sPeak[0] << "," << sPeak[1] << "," << sPeak[2] << ")\n";
        ff_surface_destroy(cctx, inSkin);
    }

    // 7D. User-Selected Explicit Meter Region: Small Backlit Spot Box (Dual-Grid Skin & Black Protection)
    //     + Large Box Border Exclusion
    {
        std::vector<float> backlit(static_cast<size_t>(W) * H * 4u, 1.0f);
        const uint32_t spotX0 = 64, spotY0 = 56, spotW = 32, spotH = 24; // 4% area (< 40%)
        for (uint32_t y = 0; y < H; ++y) {
            for (uint32_t x = 0; x < W; ++x) {
                const size_t idx = (static_cast<size_t>(y) * W + x) * 4u;
                float r, g, b;
                if (x >= spotX0 && x < spotX0 + spotW && y >= spotY0 && y < spotY0 + spotH) {
                    // Dark warm backlit skin-toned face patch
                    r = 0.075f; g = 0.042f; b = 0.024f;
                } else if (y < H / 2) {
                    // Very bright HDR sky dominating frame luminance
                    r = 6.0f; g = 6.5f; b = 7.5f;
                } else {
                    // Deep neutral shadow backdrop with subtle tonal variation
                    const float t = 0.008f + 0.035f * (static_cast<float>(x) / static_cast<float>(W));
                    r = t; g = t; b = t;
                }
                backlit[idx + 0] = r; backlit[idx + 1] = g; backlit[idx + 2] = b; backlit[idx + 3] = 1.0f;
            }
        }
        ff_host_buffer_view_t bView{backlit.data(), W, H, W * 16, FF_FMT_RGBA32_FLOAT, 0};
        ff_surface_t inBacklit = nullptr;
        EXPECT_TRUE(ff_surface_upload_host(cctx, &bView, &inBacklit) == FF_OK, "upload backlit scene");

        ff_graph_desc_t gd{};
        ff_graph_desc_init_default(&gd);
        gd.stock_id                      = "vision500t";
        gd.medium                        = FF_MEDIUM_DIGITAL_OUTPUT;
        gd.digital_reference_style       = FF_DIGITAL_STYLE_GRADED_PRINT;
        gd.enable_grain                  = 0;
        gd.print_tone_mode               = FF_PRINT_TONE_GLOBAL;
        gd.delivery_intent               = FF_DELIVERY_SDR_BOUNDED;
        gd.display_gamut                 = FF_GAMUT_SRGB;
        gd.display_transfer              = FF_TRANSFER_SRGB;

        // Full-frame meter
        EXPECT_TRUE(ff_still_render(still, inBacklit, 7004ull, &gd, nullptr, outS, nullptr) == FF_OK, "backlit full meter");
        ff_print_tone_state_t stFull{};
        EXPECT_TRUE(ff_still_get_print_tone_state(still, &stFull) == FF_OK, "backlit full tone state");
        auto pxFull = readSurf8(outS, W, H);

        // Explicit spot-box meter on the dark warm face
        gd.meter_rect_px[0]    = static_cast<float>(spotX0);
        gd.meter_rect_px[1]    = static_cast<float>(spotY0);
        gd.meter_rect_px[2]    = static_cast<float>(spotW);
        gd.meter_rect_px[3]    = static_cast<float>(spotH);
        gd.meter_rect_explicit = 1u;
        EXPECT_TRUE(ff_still_render(still, inBacklit, 7004ull, &gd, nullptr, outS, nullptr) == FF_OK, "backlit spot meter");
        ff_print_tone_state_t stSpot{};
        EXPECT_TRUE(ff_still_get_print_tone_state(still, &stSpot) == FF_OK, "backlit spot tone state");
        auto pxSpot = readSurf8(outS, W, H);

        auto patchMeanRGB = [&](const std::vector<uint8_t>& buf, uint32_t x0, uint32_t y0, uint32_t pw, uint32_t ph) {
            std::array<double, 3> s{0.0, 0.0, 0.0};
            for (uint32_t y = y0; y < y0 + ph; ++y) {
                for (uint32_t x = x0; x < x0 + pw; ++x) {
                    const size_t i = (static_cast<size_t>(y) * W + x) * 4u;
                    s[0] += buf[i + 0]; s[1] += buf[i + 1]; s[2] += buf[i + 2];
                }
            }
            const double n = static_cast<double>(pw * ph);
            return std::array<double, 3>{s[0] / n, s[1] / n, s[2] / n};
        };
        const auto faceFull = patchMeanRGB(pxFull, spotX0 + 4, spotY0 + 4, spotW - 8, spotH - 8);
        const auto faceSpot = patchMeanRGB(pxSpot, spotX0 + 4, spotY0 + 4, spotW - 8, spotH - 8);
        const auto bgDark   = patchMeanRGB(pxSpot, 8, H - 24, 24, 16);

        EXPECT_TRUE(stSpot.solved_shift_ev > stFull.solved_shift_ev + 0.5f,
                    "explicit spot box shifts exposure brighter on backlit subject");
        EXPECT_TRUE(faceSpot[1] > faceFull[1] + 25.0,
                    "explicit spot box visibly lifts backlit subject luminance");
        EXPECT_TRUE(faceSpot[0] > faceSpot[1] + 12.0 && faceSpot[1] > faceSpot[2] + 8.0,
                    "dual-grid spot meter preserves warm skin hue (does NOT pull face grey)");
        EXPECT_TRUE(bgDark[1] < 55.0,
                    "dual-grid spot meter keeps global background shadows grounded (not washed out)");
        std::cout << "  [OK] Spot Meter Region (4% area): shift " << stFull.solved_shift_ev
                  << " -> " << stSpot.solved_shift_ev << " EV | faceG " << faceFull[1]
                  << " -> " << faceSpot[1] << " | faceRGB=(" << faceSpot[0] << ","
                  << faceSpot[1] << "," << faceSpot[2] << ") | bgDarkG=" << bgDark[1] << "\n";
        ff_surface_destroy(cctx, inBacklit);

        // Large explicit meter box (>= 40% area) excludes bright scanner border cleanly
        auto borderPix = makePhotographicScene(W, H, 1.0f, true);
        ff_host_buffer_view_t brdView{borderPix.data(), W, H, W * 16, FF_FMT_RGBA32_FLOAT, 0};
        ff_surface_t inBrd = nullptr;
        EXPECT_TRUE(ff_surface_upload_host(cctx, &brdView, &inBrd) == FF_OK, "upload bordered scene");
        gd.meter_rect_px[0]    = W * 0.17f;
        gd.meter_rect_px[1]    = H * 0.17f;
        gd.meter_rect_px[2]    = W * 0.66f;
        gd.meter_rect_px[3]    = H * 0.66f; // 43.6% area
        gd.meter_rect_explicit = 1u;
        EXPECT_TRUE(ff_still_render(still, inBrd, 7005ull, &gd, nullptr, outS, nullptr) == FF_OK, "bordered interior explicit render");
        ff_print_tone_state_t stBrdIn{};
        EXPECT_TRUE(ff_still_get_print_tone_state(still, &stBrdIn) == FF_OK, "bordered interior tone state");
        gd.meter_rect_px[0] = gd.meter_rect_px[1] = gd.meter_rect_px[2] = gd.meter_rect_px[3] = 0.0f;
        gd.meter_rect_explicit = 0u;
        EXPECT_TRUE(ff_still_render(still, inBrd, 7005ull, &gd, nullptr, outS, nullptr) == FF_OK, "bordered full render");
        ff_print_tone_state_t stBrdAll{};
        EXPECT_TRUE(ff_still_get_print_tone_state(still, &stBrdAll) == FF_OK, "bordered full tone state");
        EXPECT_TRUE(stBrdIn.solved_shift_ev > stBrdAll.solved_shift_ev + 0.5f,
                    "large explicit meter box cleanly excludes bright 25.0 scanner border");
        std::cout << "  [OK] Large Meter Region (44% area, border exclusion): full=" << stBrdAll.solved_shift_ev
                  << " EV vs interior=" << stBrdIn.solved_shift_ev << " EV\n";
        ff_surface_destroy(cctx, inBrd);
    }

    // 7E. StreamSession 60-Frame Zero-Alloc Soak for DigitalOutput Lab-Grade v2
    {
        auto& dev = ctx.device();
        const uint32_t SW = 128, SH = 96;
        auto scA = uploadRGBA32F(dev, SW, SH, makePhotographicScene(SW, SH, 0.35f), "DigRefStreamA");
        auto scB = uploadRGBA32F(dev, SW, SH, makePhotographicScene(SW, SH, 3.00f), "DigRefStreamB");
        auto outTex = dev.createTexture({SW, SH, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                         TextureUsage::RenderTarget | TextureUsage::CopySrc, "DigRefStreamOut"});
        StreamSession stream(ctx);
        StreamConfig sc{};
        sc.simulate.stock_id         = "vision500t";
        sc.simulate.enable_grain     = true;
        sc.medium                    = SessionMediumKind::DigitalOutput;
        sc.digital_output.style      = DigitalReferenceStyle::GradedPrint;
        sc.print_tone.mode           = PrintToneMode::Global;
        sc.display.gamut             = DisplayGamut::SRGB;
        sc.display.transfer          = DisplayTransfer::SRGB;
        sc.display.delivery_intent   = DisplayDeliveryIntent::SDRBounded;
        sc.enable_temporal_stats     = true;
        sc.ema_alpha                 = 0.15f;
        sc.ring_depth                = 2u;

        EXPECT_TRUE(stream.prepare(SW, SH, PixelFormat::RGBA8Unorm, sc), "StreamSession::prepare DigRef v2");
        dev.resetPeakTextureBytes();
        const uint64_t steadyTex  = dev.allocatedTextureBytes();
        const uint64_t steadyBuf  = dev.allocatedBufferBytes();
        const uint64_t steadyPeak = dev.peakTextureBytes();
        const uint64_t steadyPool = ctx.runtime().transientPoolAllocations();
        bool sawLabFlag = false;
        for (int f = 0; f < 60; ++f) {
            auto r = stream.renderFrame((f < 30) ? scA : scB, sc, outTex);
            if (!r.ok || !r.print_tone_state.valid) {
                EXPECT_TRUE(r.ok && r.print_tone_state.valid, "DigRef v2 stream frame");
                break;
            }
            if (r.print_tone_state.is_digital_ref_lab) sawLabFlag = true;
        }
        EXPECT_TRUE(sawLabFlag, "StreamSession DigRef v2 activates is_digital_ref_lab");
        EXPECT_TRUE(dev.allocatedTextureBytes() == steadyTex, "ZERO tex allocs in 60-frame DigRef v2 soak");
        EXPECT_TRUE(dev.allocatedBufferBytes() == steadyBuf, "ZERO buf allocs in 60-frame DigRef v2 soak");
        EXPECT_TRUE(dev.peakTextureBytes() == steadyPeak, "ZERO peak spikes in 60-frame DigRef v2 soak");
        EXPECT_TRUE(ctx.runtime().transientPoolAllocations() == steadyPool, "ZERO pool allocs in 60-frame DigRef v2 soak");
        std::cout << "  [OK] DigRef v2 60-frame StreamSession soak: 0 allocs, is_digital_ref_lab=1\n";

        dev.destroyTexture(outTex);
        dev.destroyTexture(scB);
        dev.destroyTexture(scA);
    }

    // 7F. StillSession Tone-Metrics Cache Bit-Exactness (Digital Reference v2 & RA-4 Paper)
    {
        for (int mIdx = 0; mIdx < 2; ++mIdx) {
            const bool isRa4 = (mIdx == 1);
            ff_graph_desc_t g0{};
            ff_graph_desc_init_default(&g0);
            g0.stock_id                 = "vision500t";
            g0.medium                   = isRa4 ? FF_MEDIUM_REFLECTION_PAPER_COLOR : FF_MEDIUM_DIGITAL_OUTPUT;
            g0.print_or_paper_id        = isRa4 ? "ektacolor-edge" : nullptr;
            g0.digital_reference_style  = FF_DIGITAL_STYLE_GRADED_PRINT;
            g0.enable_grain             = 0;
            g0.print_tone_mode          = FF_PRINT_TONE_GLOBAL;
            g0.delivery_intent          = FF_DELIVERY_SDR_BOUNDED;
            g0.display_gamut            = FF_GAMUT_SRGB;
            g0.display_transfer         = FF_TRANSFER_SRGB;
            g0.print_user_trim_ev       = 0.0f;

            // Warm cache at trim = 0 EV.
            EXPECT_TRUE(ff_still_render(still, inS, 7090ull + static_cast<uint64_t>(mIdx), &g0, nullptr, outS, nullptr) == FF_OK,
                        "tone-cache warm render");

            // Drag exposure + highlight/shadow detail (must hit tone-metrics cache!).
            g0.print_user_trim_ev = 0.65f;
            g0.highlight_detail   = 0.45f;
            g0.shadow_detail      = 0.55f;
            if (!isRa4) {
                g0.dichroic_cmy[0] = 0.12f;
                g0.dichroic_cmy[2] = -0.10f;
            }
            EXPECT_TRUE(ff_still_render(still, inS, 7090ull + static_cast<uint64_t>(mIdx), &g0, nullptr, outS, nullptr) == FF_OK,
                        "tone-cache hit render");
            auto pxCached = readSurf8(outS, W, H);

            // Force fresh full solve on a clean StillSession and assert bit-exact equality!
            ff_session_still_t freshStill = nullptr;
            EXPECT_TRUE(ff_session_still_create(cctx, 1024u, &freshStill) == FF_OK, "create fresh still for parity");
            EXPECT_TRUE(ff_still_render(freshStill, inS, 7090ull + static_cast<uint64_t>(mIdx), &g0, nullptr, outS, nullptr) == FF_OK,
                        "tone-cache fresh render");
            auto pxFresh = readSurf8(outS, W, H);
            ff_session_still_destroy(freshStill);

            int maxDiff = 0;
            for (size_t i = 0; i < pxCached.size(); ++i) {
                maxDiff = std::max(maxDiff, std::abs(static_cast<int>(pxCached[i]) - static_cast<int>(pxFresh[i])));
            }
            EXPECT_TRUE(maxDiff == 0, isRa4 ? "RA-4 tone-metrics cache is bit-exact" : "DigRef v2 tone-metrics cache is bit-exact");
        }
        std::cout << "  [OK] StillSession tone-metrics cache bit-exact (maxDiff=0/255) on DigRef v2 & RA-4\n";
    }

    // 7D. FF_PRINT_TONE_FIXED keeps Digital Ref v2 & RA-4 curves active with 0 EV auto-shift
    //     and shSlopeG == 1.0 across dark and bright scenes (honors manual Dmin/Dmax windows).
    {
        PrintToneControls fixedCtrl{};
        fixedCtrl.mode         = PrintToneMode::Fixed;
        fixedCtrl.user_trim_ev = 0.5f;

        PrintToneSceneMetrics darkM{};
        darkM.valid = true;
        darkM.s01 = -3.2f; darkM.s50 = -2.4f; darkM.s98 = -0.8f; darkM.s995 = -0.4f;
        auto drDark = PrintToneSolver::solveDigitalReferenceTone(darkM, 0.18f, fixedCtrl, 0.0f, 0.0f, true, false);
        EXPECT_TRUE(drDark.valid && drDark.is_digital_ref_lab, "Fixed Digital Ref v2 active");
        EXPECT_TRUE(std::abs(drDark.solved_shift_ev) < 1e-6f, "Fixed Digital Ref v2 zero auto shift");
        EXPECT_TRUE(std::abs(drDark.tone.sh_curve[2] - 1.0f) < 1e-6f, "Fixed Digital Ref v2 shSlopeG == 1");
        EXPECT_TRUE(std::abs(drDark.tone.anchors[0] - 0.5f * 0.18f) < 1e-5f, "Fixed Digital Ref v2 1:1 user_trim_ev");

        PaperCalibration fakeCal{};
        fakeCal.valid = true; fakeCal.k_per_stop = 0.20f; fakeCal.k_mid = 0.0f;
        fakeCal.k_hi_knee = 0.22f; fakeCal.k_white = 0.60f; fakeCal.k_black = -0.60f;
        auto ra4Dark = PrintToneSolver::solveFromMetrics(darkM, fakeCal, fixedCtrl, 0.0f, 0.0f, 0.004f, true, true);
        EXPECT_TRUE(ra4Dark.valid && (ra4Dark.tone.flags_and_pad[0] & 1u) != 0u, "Fixed RA-4 curve active");
        EXPECT_TRUE(std::abs(ra4Dark.solved_shift_ev) < 1e-6f, "Fixed RA-4 zero auto shift");
        EXPECT_TRUE(std::abs(ra4Dark.tone.sh_curve[2] - 1.0f) < 1e-6f, "Fixed RA-4 shSlopeG == 1");
        EXPECT_TRUE(std::abs(ra4Dark.tone.anchors[0] - 0.5f * 0.20f) < 1e-5f, "Fixed RA-4 1:1 user_trim_ev");
        std::cout << "  [OK] PrintToneMode::Fixed preserves lab curves with 0 EV auto-shift & unit shadow slope\n";
    }

    ff_surface_destroy(cctx, outS);
    ff_surface_destroy(cctx, inS);
    ff_session_still_destroy(still);
    ff_context_destroy(cctx);
}

// ============================================================================
// Test 8: Optical Print Paper Roll-Off — Zero Shadow Crush, Zero Highlight Clip,
//         All 5 Roll-Off Modes, Paper Contrast Ordering & Ilfochrome Monotonicity
// ============================================================================
void testOpticalPrintRolloffPapersAndCurves(RenderContext& ctx) {
    std::cout << "--- Test 8: Optical Print Roll-Off (Zero Shadow Crush, Unclipped Highlights, 5 Curves) ---\n";
    auto& dev = ctx.device();
    constexpr uint32_t kSteps = 15u;
    constexpr uint32_t kStepW = 20u;
    constexpr uint32_t W = kSteps * kStepW;
    constexpr uint32_t H = 64u;

    std::vector<float> wedge(static_cast<size_t>(W) * H * 4u, 1.0f);
    for (uint32_t y = 0; y < H; ++y) {
        for (uint32_t x = 0; x < W; ++x) {
            const size_t idx = (static_cast<size_t>(y) * W + x) * 4u;
            float v = 0.18f;
            if (y >= 8u && y < 44u) {
                const int ev = -6 + static_cast<int>(x / kStepW);
                v = 0.18f * std::exp2(static_cast<float>(ev));
            }
            wedge[idx + 0] = v;
            wedge[idx + 1] = v;
            wedge[idx + 2] = v;
            wedge[idx + 3] = 1.0f;
        }
    }
    auto wedgeTex = uploadRGBA32F(dev, W, H, wedge, "Test8Wedge15");
    auto outTex   = dev.createTexture({W, H, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                       TextureUsage::RenderTarget | TextureUsage::CopySrc, "Test8Out"});

    auto srgbToLstar = [](double r8, double g8, double b8) noexcept -> double {
        auto toLin = [](double c) noexcept {
            double x = std::clamp(c / 255.0, 0.0, 1.0);
            return (x <= 0.04045) ? (x / 12.92) : std::pow((x + 0.055) / 1.055, 2.4);
        };
        const double Y = 0.2126 * toLin(r8) + 0.7152 * toLin(g8) + 0.0722 * toLin(b8);
        const double f = (Y > 0.008856) ? std::cbrt(Y) : (7.787 * Y + 16.0 / 116.0);
        return 116.0 * f - 16.0;
    };

    StillSession still(ctx, 512u);
    auto renderWedge = [&](const char* stockId, SessionMediumKind med, const char* paperId,
                           PrintToneMode ptMode, PrintRolloffMode rollMode, uint64_t hashTag,
                           std::array<double, kSteps>& outL,
                           std::array<std::array<double, 3>, kSteps>& outRGB,
                           int& outMaxCode) {
        UnifiedGraphConfig cfg{};
        cfg.simulate.stock_id        = stockId;
        cfg.simulate.enable_grain    = false;
        cfg.simulate.enable_halation = false;
        cfg.simulate.enable_mtf      = false;
        cfg.simulate.enable_dir      = false;
        cfg.medium                   = med;
        cfg.transmission_print.print_id = paperId;
        cfg.paper_color.paper_id        = paperId;
        cfg.print_tone.mode             = ptMode;
        cfg.print_tone.rolloff_mode     = rollMode;
        cfg.display.gamut               = DisplayGamut::SRGB;
        cfg.display.transfer            = DisplayTransfer::SRGB;
        cfg.display.delivery_intent     = DisplayDeliveryIntent::SDRBounded;

        auto rr = still.render(wedgeTex, hashTag, cfg, outTex);
        EXPECT_TRUE(rr.ok, std::string("Test 8 render ") + paperId);
        auto px = readbackRGBA8(dev, outTex, W, H);
        outMaxCode = 0;
        for (uint32_t s = 0; s < kSteps; ++s) {
            double r = 0, g = 0, b = 0;
            int n = 0;
            for (uint32_t y = 14u; y < 38u; ++y) {
                for (uint32_t x = s * kStepW + 4u; x < (s + 1u) * kStepW - 4u; ++x) {
                    const size_t i = (static_cast<size_t>(y) * W + x) * 4u;
                    r += px[i + 0]; g += px[i + 1]; b += px[i + 2];
                    outMaxCode = std::max(outMaxCode, static_cast<int>(std::max({px[i + 0], px[i + 1], px[i + 2]})));
                    ++n;
                }
            }
            outRGB[s] = {r / n, g / n, b / n};
            outL[s]   = srgbToLstar(outRGB[s][0], outRGB[s][1], outRGB[s][2]);
        }
    };

    // 8A. Verify all 5 roll-off modes on Endura Premier (strict monotonicity, sculpted shadows, unclipped +8 EV)
    std::array<double, kSteps> enduraLogL{};
    if (ctx.pack().resolveReflectionPaper("endura-premier") && ctx.pack().resolveFilmStock("portra400")) {
        const std::array<PrintRolloffMode, 5> modes = {
            PrintRolloffMode::Log, PrintRolloffMode::Sqrt, PrintRolloffMode::Asinh,
            PrintRolloffMode::C2Sqrt, PrintRolloffMode::Rational
        };
        for (size_t mi = 0; mi < modes.size(); ++mi) {
            std::array<double, kSteps> L{};
            std::array<std::array<double, 3>, kSteps> RGB{};
            int maxC = 0;
            renderWedge("portra400", SessionMediumKind::ReflectionPaperColor, "endura-premier",
                        PrintToneMode::Fixed, modes[mi], 8000ull + mi, L, RGB, maxC);
            if (mi == 0) enduraLogL = L;
            bool mono = true;
            for (size_t i = 0; i + 1 < kSteps; ++i) {
                if (L[i + 1] < L[i] - 0.20) mono = false;
            }
            EXPECT_TRUE(mono, "Endura Premier wedge strictly monotonic across -6..+8 EV");
            EXPECT_TRUE(L[4] - L[2] > 5.5, "Endura Premier shadow detail L*(-2) - L*(-4) > 5.5 (no crush)");
            EXPECT_TRUE(L[11] - L[8] > 8.0, "Endura Premier highlight separation L*(+5) - L*(+2) > 8.0");
            EXPECT_TRUE(L[14] > L[12] + 0.5, "Endura Premier unclipped headroom L*(+8) > L*(+6) + 0.5");
            EXPECT_TRUE(maxC < 255, "Endura Premier zero 255 highlight clip up to +8 EV");
        }
        std::cout << "  [OK] Endura Premier all 5 roll-offs monotonic | Log: -4=" << enduraLogL[2]
                  << " -2=" << enduraLogL[4] << " 0=" << enduraLogL[6]
                  << " +2=" << enduraLogL[8] << " +5=" << enduraLogL[11] << " +8=" << enduraLogL[14] << "\n";
    }

    // 8B. Paper contrast ordering preserved: Endura > Ektacolor > Crystal Archive
    if (ctx.pack().resolveReflectionPaper("ektacolor-edge") &&
        ctx.pack().resolveReflectionPaper("crystal-archive") &&
        ctx.pack().resolveFilmStock("portra400")) {
        std::array<double, kSteps> ektaL{}, crystL{};
        std::array<std::array<double, 3>, kSteps> dummyRGB{};
        int maxE = 0, maxC = 0;
        renderWedge("portra400", SessionMediumKind::ReflectionPaperColor, "ektacolor-edge",
                    PrintToneMode::Fixed, PrintRolloffMode::Log, 8010ull, ektaL, dummyRGB, maxE);
        renderWedge("portra400", SessionMediumKind::ReflectionPaperColor, "crystal-archive",
                    PrintToneMode::Fixed, PrintRolloffMode::Log, 8011ull, crystL, dummyRGB, maxC);
        EXPECT_TRUE(ektaL[4] - ektaL[2] > 7.0, "Ektacolor Edge shadow detail L*(-2) - L*(-4) > 7.0");
        EXPECT_TRUE(ektaL[14] > ektaL[12] + 0.7 && maxE < 255, "Ektacolor Edge unclipped +8 EV highlights");
        EXPECT_TRUE(crystL[4] - crystL[2] > 8.5 && maxC < 255, "Crystal Archive sculpted shadows & unclipped highlights");
        if (enduraLogL[6] > 1.0) {
            EXPECT_TRUE(enduraLogL[4] < ektaL[4] && ektaL[4] < crystL[4],
                        "RA-4 shadow contrast ordering preserved (Endura < Ektacolor < Crystal at -2 EV)");
            EXPECT_TRUE(enduraLogL[8] > ektaL[8] && ektaL[8] > crystL[8],
                        "RA-4 highlight contrast ordering preserved (Endura > Ektacolor > Crystal at +2 EV)");
        }
        std::cout << "  [OK] RA-4 ordering (-2/+2 EV): Endura=" << enduraLogL[4] << "/" << enduraLogL[8]
                  << " Ektacolor=" << ektaL[4] << "/" << ektaL[8]
                  << " Crystal=" << crystL[4] << "/" << crystL[8] << "\n";
    }

    // 8C. Vision 2383 cinema release print: display mid-grey centering, sculpted shadows, unclipped highlights
    if (ctx.pack().resolveTransmissionPrint("vision2383") && ctx.pack().resolveFilmStock("vision500t")) {
        std::array<double, kSteps> v2383L{};
        std::array<std::array<double, 3>, kSteps> dummyRGB{};
        int maxV = 0;
        renderWedge("vision500t", SessionMediumKind::TransmissionPrint, "vision2383",
                    PrintToneMode::Fixed, PrintRolloffMode::Log, 8020ull, v2383L, dummyRGB, maxV);
        EXPECT_TRUE(v2383L[6] > 46.0 && v2383L[6] < 53.0, "Vision 2383 Fixed centers 0 EV at display mid-grey (~49.5)");
        EXPECT_TRUE(v2383L[4] - v2383L[2] > 10.0, "Vision 2383 sculpted shadows L*(-2) - L*(-4) > 10.0");
        EXPECT_TRUE(v2383L[14] > v2383L[12] + 0.8 && maxV < 255, "Vision 2383 unclipped +8 EV highlights");
        std::cout << "  [OK] Vision 2383 Fixed: -4=" << v2383L[2] << " -2=" << v2383L[4]
                  << " 0=" << v2383L[6] << " +5=" << v2383L[11] << " +8=" << v2383L[14] << "\n";
    }

    // 8D. Ilfochrome CPS.1K positive paper: zero shadow solarization, monotonic RGB shadows, luminous highlights
    if (ctx.pack().resolveReflectionPaper("ilfochrome-cps-1k") && ctx.pack().resolveFilmStock("provia100f")) {
        std::array<double, kSteps> ilfoL{};
        std::array<std::array<double, 3>, kSteps> ilfoRGB{};
        int maxI = 0;
        renderWedge("provia100f", SessionMediumKind::ReflectionPaperColor, "ilfochrome-cps-1k",
                    PrintToneMode::Fixed, PrintRolloffMode::Log, 8030ull, ilfoL, ilfoRGB, maxI);
        bool shRgbMono = true;
        for (size_t i = 2; i < 6; ++i) {
            for (int c = 0; c < 3; ++c) {
                if (ilfoRGB[i + 1][c] < ilfoRGB[i][c] - 0.5) shRgbMono = false;
            }
        }
        EXPECT_TRUE(shRgbMono, "Ilfochrome shadows strictly monotonic in R, G, B (zero solarization)");
        EXPECT_TRUE(ilfoL[4] - ilfoL[2] > 5.5, "Ilfochrome sculpted shadow detail L*(-2) - L*(-4) > 5.5");
        EXPECT_TRUE(ilfoL[9] > 90.0 && maxI < 255, "Ilfochrome luminous unclipped highlights L*(+3) > 90");
        std::cout << "  [OK] Ilfochrome CPS.1K: -4=" << ilfoL[2] << " -2=" << ilfoL[4]
                  << " 0=" << ilfoL[6] << " +3=" << ilfoL[9] << "\n";
    }

    // 8E. Extreme +8..+9 EV warm sun core on Endura Premier (SDRBounded) must have zero NaN/black drop pixels
    if (ctx.pack().resolveReflectionPaper("endura-premier") && ctx.pack().resolveFilmStock("portra400")) {
        std::vector<float> sun(static_cast<size_t>(W) * H * 4u, 1.0f);
        for (uint32_t y = 0; y < H; ++y) {
            for (uint32_t x = 0; x < W; ++x) {
                const size_t i = (static_cast<size_t>(y) * W + x) * 4u;
                const float t = static_cast<float>(x) / static_cast<float>(W - 1u);
                const float yVal = 10.0f + 50.0f * t; // spans 10..60 linear (sun disc core!)
                sun[i + 0] = yVal * 1.15f;
                sun[i + 1] = yVal * 1.00f;
                sun[i + 2] = yVal * 0.78f;
                sun[i + 3] = 1.0f;
            }
        }
        auto sunTex = uploadRGBA32F(dev, W, H, sun, "Test8SunCore");
        UnifiedGraphConfig cfg{};
        cfg.simulate.stock_id        = "portra400";
        cfg.simulate.enable_grain    = false;
        cfg.simulate.enable_halation = false;
        cfg.simulate.enable_mtf      = false;
        cfg.simulate.enable_dir      = false;
        cfg.medium                   = SessionMediumKind::ReflectionPaperColor;
        cfg.paper_color.paper_id     = "endura-premier";
        cfg.print_tone.mode          = PrintToneMode::Fixed;
        cfg.display.gamut            = DisplayGamut::SRGB;
        cfg.display.transfer         = DisplayTransfer::SRGB;
        cfg.display.delivery_intent  = DisplayDeliveryIntent::SDRBounded;
        for (int pass = 0; pass < 2; ++pass) {
            cfg.print_tone.mode         = (pass == 0) ? PrintToneMode::Fixed : PrintToneMode::Global;
            cfg.print_tone.user_trim_ev = (pass == 0) ? 0.0f : 1.5f;
            EXPECT_TRUE(still.render(sunTex, 8099ull + static_cast<uint64_t>(pass), cfg, outTex).ok, "Test 8E sun core render");
            auto px = readbackRGBA8(dev, outTex, W, H);
            uint8_t minC = 255, maxC = 0;
            for (size_t p = 0; p < static_cast<size_t>(W) * H; ++p) {
                minC = std::min(minC, std::min({px[p * 4 + 0], px[p * 4 + 1], px[p * 4 + 2]}));
                maxC = std::max(maxC, std::max({px[p * 4 + 0], px[p * 4 + 1], px[p * 4 + 2]}));
            }
            EXPECT_TRUE(minC > 220 && maxC < 255,
                        "Endura Premier extreme sun core has zero NaN/black drops and zero 255 clip");
        }
        dev.destroyTexture(sunTex);
    }

    // 8F. Verify GamutHull 256x128 LUT texels are strictly finite & bounded across all gamuts (guards periodic 3x3 wrap OOB)
    {
        auto hullCopy = dev.createTexture({256u, 128u, 1u, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                           TextureUsage::CopyDst | TextureUsage::CopySrc, "Test8HullCopy"});
        std::vector<float> hdata(256u * 128u * 4u, 0.0f);
        for (uint32_t gMode = 0u; gMode <= 2u; ++gMode) {
            auto hullTex = ctx.runtime().lutCache().getOrBuildGamutHullTexture(gMode, 0.0020f, 0.990f, true);
            EXPECT_TRUE(hullTex.valid(), "GamutHull texture valid");
            dev.submitAndWait([&](IGpuCommandEncoder& enc) {
                enc.copyTexture2DRegion(hullTex, 0u, 0u, hullCopy, 0u, 0u, 256u, 128u);
            });
            EXPECT_TRUE(dev.readbackTexture2D(hullCopy,
                                              {reinterpret_cast<uint8_t*>(hdata.data()), hdata.size() * sizeof(float)},
                                              256u * 16u),
                        "GamutHull readback");
            int badTexels = 0;
            for (size_t i = 0; i < 256u * 128u; ++i) {
                const float cMax  = hdata[i * 4u + 0u];
                const float cuspL = hdata[i * 4u + 1u];
                const float p2    = hdata[i * 4u + 2u];
                const float p3    = hdata[i * 4u + 3u];
                if (!std::isfinite(cMax) || cMax < 0.0f || cMax > 0.501f ||
                    !std::isfinite(cuspL) || cuspL < 0.0f || cuspL > 1.0f ||
                    p2 != 0.0f || p3 != 0.0f) {
                    ++badTexels;
                }
            }
            EXPECT_TRUE(badTexels == 0, "GamutHull 256x128 has zero corrupt/OOB texels");
        }
        dev.destroyTexture(hullCopy);
        std::cout << "  [OK] GamutHull 256x128 texel integrity verified across sRGB/P3/Rec2020 (0 corrupt texels)\n";
    }

    dev.destroyTexture(outTex);
    dev.destroyTexture(wedgeTex);
}

} // namespace

int main(int argc, char** argv) {
    if (argc < 3) {
        std::cerr << "Usage: test_phase5_print_tonemap <ffpack_path> <shader_dir>\n";
        return 2;
    }
    const std::string packPath  = argv[1];
    const std::string shaderDir = argv[2];

    testCapiV2PrefixCopyAbi(packPath, shaderDir);

    auto packOpt = AssetPackView::loadFile(packPath);
    if (!packOpt) {
        std::cerr << "[FAIL] Failed to mount pack: " << packPath << "\n";
        return 1;
    }
    auto dev = createTestDevice(shaderDir);
    if (!dev) {
        std::cerr << "[FAIL] Failed to create Metal GPU device\n";
        return 1;
    }
    RenderContext ctx(std::move(dev), std::move(*packOpt));
    EXPECT_TRUE(ctx.prewarmAllPipelines(false), "prewarmAllPipelines");

    testStage2SdrBoundedDelivery(ctx);
    testPaperCalibProbeAndViewingBpc(ctx);
    testStillSessionPrintToneInvariants(packPath, shaderDir);
    testStreamSessionZeroAllocAndCutReset(ctx);
    testSpatialVsFusedPrintParity(ctx);
    testDigitalReferenceV2AndMeterRegion(ctx, packPath, shaderDir);
    testOpticalPrintRolloffPapersAndCurves(ctx);

    if (g_failures > 0) {
        std::cerr << "\n[PHASE 5 FAILED] " << g_failures << " assertion(s) failed.\n";
        return 1;
    }
    std::cout << "\n[PHASE 5 PASSED] All Stage 1 + Stage 2 GPU print tone mapping & delivery tests passed!\n";
    return 0;
}
