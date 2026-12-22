// Phase 6 Print HDR Physics, Stage 2 Filmic Shoulder, BT.2408 PQ/HLG,
// GPU Lightroom-Style 384-Bin HDR Histogram, and ISO 21496-1 Adaptive Preview Composite Suite.

#include "test_gpu.hpp"

#include "film/capi/film_capi.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <iostream>
#include <string>
#include <vector>

namespace {

int g_failures = 0;

#define EXPECT_TRUE(cond, msg)                                                           \
    do {                                                                                 \
        if (!(cond)) {                                                                   \
            std::cerr << "  [FAIL] " << (msg) << " (" << #cond << ")\n";                 \
            ++g_failures;                                                                \
        }                                                                                \
    } while (0)

// IEEE-754 float16 <-> float32 helpers for RGBA16F GPU surface upload/readback
uint16_t f32ToF16(float value) {
    uint32_t bits = 0;
    std::memcpy(&bits, &value, sizeof(bits));
    uint32_t sign = (bits >> 16) & 0x8000u;
    int32_t  exp  = static_cast<int32_t>((bits >> 23) & 0xFFu) - 127 + 15;
    uint32_t mant = bits & 0x7FFFFFu;
    if (exp <= 0) return static_cast<uint16_t>(sign);
    if (exp >= 31) return static_cast<uint16_t>(sign | 0x7C00u);
    return static_cast<uint16_t>(sign | (static_cast<uint32_t>(exp) << 10) | ((mant + 0x1000u) >> 13));
}

float f16ToF32(uint16_t h) {
    uint32_t sign = static_cast<uint32_t>(h & 0x8000u) << 16;
    uint32_t exp  = (h >> 10) & 0x1Fu;
    uint32_t mant = h & 0x3FFu;
    uint32_t bits = 0;
    if (exp == 0) {
        if (mant == 0) bits = sign;
        else {
            float v = std::ldexp(static_cast<float>(mant), -24);
            return sign ? -v : v;
        }
    } else if (exp == 31) {
        bits = sign | 0x7F800000u | (mant << 13);
    } else {
        bits = sign | ((exp + 112u) << 23) | (mant << 13);
    }
    float out = 0.0f;
    std::memcpy(&out, &bits, sizeof(out));
    return out;
}

ff_surface_t uploadRgba32f(ff_context_t ctx, uint32_t w, uint32_t h, const std::vector<float>& data) {
    ff_host_buffer_view_t hv{};
    hv.data             = const_cast<float*>(data.data());
    hv.width            = w;
    hv.height           = h;
    hv.row_stride_bytes = w * 16u;
    hv.pixel_format     = FF_FMT_RGBA32_FLOAT;
    hv.color_space      = 0u;
    ff_surface_t surf   = nullptr;
    ff_status_t st      = ff_surface_upload_host(ctx, &hv, &surf);
    EXPECT_TRUE(st == FF_OK && surf != nullptr, "uploadRgba32f succeeded");
    return surf;
}

std::vector<float> readbackRgba16f(ff_context_t ctx, ff_surface_t surf, uint32_t w, uint32_t h) {
    std::vector<uint16_t> raw(static_cast<size_t>(w) * h * 4u, 0u);
    ff_host_buffer_view_t hv{};
    hv.data             = raw.data();
    hv.width            = w;
    hv.height           = h;
    hv.row_stride_bytes = w * 8u;
    hv.pixel_format     = FF_FMT_RGBA16_FLOAT;
    hv.color_space      = 2u;
    ff_status_t st      = ff_surface_readback_host(ctx, surf, &hv);
    EXPECT_TRUE(st == FF_OK, "readbackRgba16f succeeded");
    std::vector<float> out(raw.size(), 0.0f);
    for (size_t i = 0; i < raw.size(); ++i) out[i] = f16ToF32(raw[i]);
    return out;
}

std::array<float, 3> samplePatchMean(const std::vector<float>& rgba, uint32_t w, uint32_t patchIdx, uint32_t patchW, uint32_t h) {
    double r = 0, g = 0, b = 0;
    int n = 0;
    uint32_t x0 = patchIdx * patchW + 4u;
    uint32_t x1 = (patchIdx + 1u) * patchW - 4u;
    for (uint32_t y = 8u; y + 8u < h; ++y) {
        for (uint32_t x = x0; x < x1; ++x) {
            size_t idx = (static_cast<size_t>(y) * w + x) * 4u;
            r += rgba[idx + 0];
            g += rgba[idx + 1];
            b += rgba[idx + 2];
            ++n;
        }
    }
    if (n == 0) return {0.0f, 0.0f, 0.0f};
    return {static_cast<float>(r / n), static_cast<float>(g / n), static_cast<float>(b / n)};
}

} // namespace

int main(int argc, char** argv) {
    if (argc < 3) {
        std::cerr << "Usage: test_phase6_hdr_print <pack.ffpack> <metal_shader_dir>\n";
        return 2;
    }
    const char* packPath  = argv[1];
    const char* shaderDir = argv[2];

    ff_context_desc_t cdesc{};
    cdesc.backend              = test_gpu_backend(shaderDir);
    cdesc.compiled_shader_dir  = shaderDir;
    cdesc.initial_pack_path    = packPath;
    cdesc.lut_cache_entries    = 32;
    cdesc.transient_pool_bytes = 128ull * 1024 * 1024;

    ff_context_t ctx = nullptr;
    EXPECT_TRUE(ff_context_create(&cdesc, &ctx) == FF_OK && ctx != nullptr, "ff_context_create");
    if (!ctx) return 1;

    ff_session_still_t still = nullptr;
    EXPECT_TRUE(ff_session_still_create(ctx, 512u, &still) == FF_OK && still != nullptr, "ff_session_still_create");
    if (!still) { ff_context_destroy(ctx); return 1; }

    // Balanced-key HDR test chart (256x128): bottom half is 18% mid-grey ground (realistic scene key),
    // top half has 8 stepped patches: 0=black(0.002), 1=shadow(0.045), 2=midgrey(0.18), 3=diffuseWhite(1.0),
    // 4=+1EV(2.0), 5=+2.5EV(5.65), 6=+4EV(16.0), 7=saturated warm neon highlight(18.0, 5.0, 1.2)
    constexpr uint32_t kPatches = 8u;
    constexpr uint32_t kPatchW  = 32u;
    constexpr uint32_t kW       = kPatches * kPatchW;
    constexpr uint32_t kH       = 128u;
    constexpr uint32_t kPatchH  = 64u;
    const std::array<std::array<float, 3>, kPatches> kColors = {{
        {0.002f, 0.002f, 0.002f},
        {0.045f, 0.045f, 0.045f},
        {0.18f,  0.18f,  0.18f},
        {1.0f,   1.0f,   1.0f},
        {2.0f,   2.0f,   2.0f},
        {5.65f,  5.65f,  5.65f},
        {16.0f,  16.0f,  16.0f},
        {18.0f,  5.0f,   1.2f},
    }};
    std::vector<float> scene(static_cast<size_t>(kW) * kH * 4u, 1.0f);
    for (uint32_t y = 0; y < kH; ++y) {
        for (uint32_t x = 0; x < kW; ++x) {
            size_t idx = (static_cast<size_t>(y) * kW + x) * 4u;
            if (y < kPatchH) {
                uint32_t p = x / kPatchW;
                scene[idx + 0] = kColors[p][0];
                scene[idx + 1] = kColors[p][1];
                scene[idx + 2] = kColors[p][2];
            } else {
                scene[idx + 0] = 0.18f;
                scene[idx + 1] = 0.18f;
                scene[idx + 2] = 0.18f;
            }
            scene[idx + 3] = 1.0f;
        }
    }

    ff_surface_t inSurf = uploadRgba32f(ctx, kW, kH, scene);
    ff_surface_t outHdr = nullptr, outSdr = nullptr;
    EXPECT_TRUE(ff_surface_create(ctx, kW, kH, FF_FMT_RGBA16_FLOAT,
                                  FF_USAGE_RENDER_TARGET | FF_USAGE_SAMPLED | FF_USAGE_STORAGE | FF_USAGE_COPY_SRC,
                                  &outHdr) == FF_OK, "create outHdr");
    EXPECT_TRUE(ff_surface_create(ctx, kW, kH, FF_FMT_RGBA16_FLOAT,
                                  FF_USAGE_RENDER_TARGET | FF_USAGE_SAMPLED | FF_USAGE_STORAGE | FF_USAGE_COPY_SRC,
                                  &outSdr) == FF_OK, "create outSdr");

    // ── Test 1: True Extended Print Latitude on Digital Reference v2, Vision 2383, and RA-4 ──
    std::cout << "--- Test 1: True Extended Print Latitude across Digital Ref, Vision 2383, RA-4 ---\n";
    auto runMediumCheck = [&](const char* label, ff_medium_kind_t medium, const char* printId, uint32_t style) {
        ff_graph_desc_t d{};
        ff_graph_desc_init_default(&d);
        d.stock_id                 = "vision500t";
        d.medium                   = medium;
        d.print_or_paper_id        = printId;
        d.digital_reference_style  = style;
        d.enable_mtf               = 0;
        d.enable_halation          = 0;
        d.enable_dir               = 0;
        d.enable_grain             = 0;
        d.hdr_headroom             = 16.0f;
        d.hdr_range                = 1.0f;
        d.print_tone_mode          = FF_PRINT_TONE_GLOBAL;
        d.display_gamut            = FF_GAMUT_DISPLAY_P3;
        d.display_transfer         = FF_TRANSFER_LINEAR;

        // SDR render
        d.delivery_intent          = FF_DELIVERY_SDR_BOUNDED;
        d.print_hdr_headroom_stops = 0.0f;
        ff_still_render_result_t rrSdr{};
        EXPECT_TRUE(ff_still_render(still, inSurf, 0x1001ull, &d, nullptr, outSdr, &rrSdr) == FF_OK,
                    std::string(label) + " SDR render ok");
        auto sdrPx = readbackRgba16f(ctx, outSdr, kW, kH);

        // Print HDR (+3.0 EV = 8.0x peak)
        d.delivery_intent            = FF_DELIVERY_HDR;
        d.print_hdr_headroom_stops   = 3.0f;
        d.print_hdr_shoulder         = 0.5f;
        d.print_hdr_specular_expand  = 0.0f;
        d.print_hdr_highlight_chroma = 0.65f;
        ff_still_render_result_t rrHdr{};
        EXPECT_TRUE(ff_still_render(still, inSurf, 0x1001ull, &d, nullptr, outHdr, &rrHdr) == FF_OK,
                    std::string(label) + " HDR render ok");
        EXPECT_TRUE(rrHdr.developed_cache_hit != 0, std::string(label) + " reused DevelopedFilm cache");
        auto hdrPx = readbackRgba16f(ctx, outHdr, kW, kH);

        auto sdrHi  = samplePatchMean(sdrPx, kW, 6, kPatchW, kPatchH);
        auto hdrMid = samplePatchMean(hdrPx, kW, 2, kPatchW, kPatchH);
        auto hdrP4  = samplePatchMean(hdrPx, kW, 4, kPatchW, kPatchH);
        auto hdrP5  = samplePatchMean(hdrPx, kW, 5, kPatchW, kPatchH);
        auto hdrP6  = samplePatchMean(hdrPx, kW, 6, kPatchW, kPatchH);

        std::cout << "  " << label << ": sdrHi=" << sdrHi[1]
                  << " hdrMid=" << hdrMid[1]
                  << " hdr(+1/+2/+3.5)=" << hdrP4[1] << "/" << hdrP5[1] << "/" << hdrP6[1] << "\n";

        EXPECT_TRUE(sdrHi[1] <= 1.01f, std::string(label) + " SDR bounded <= 1.0");
        EXPECT_TRUE(hdrMid[1] > 0.08f && hdrMid[1] < 0.35f, std::string(label) + " HDR mid-grey stays anchored");
        EXPECT_TRUE(hdrP6[1] > 1.35f && hdrP6[1] <= 8.05f, std::string(label) + " HDR highlights extend > 1.35 and <= 8.0");
        EXPECT_TRUE(hdrP6[1] > hdrP5[1] && hdrP5[1] > hdrP4[1], std::string(label) + " HDR highlights strictly monotonic");
    };

    runMediumCheck("DigitalRef v2", FF_MEDIUM_DIGITAL_OUTPUT, "", FF_DIGITAL_STYLE_AUTO_LEVELS);
    if (ff_pack_has_print(ctx, "vision2383")) {
        runMediumCheck("Vision 2383", FF_MEDIUM_TRANSMISSION_PRINT, "vision2383", 0);
    }
    if (ff_pack_has_paper(ctx, "ra4_color_paper")) {
        // Use Portra 400 (matched still negative gamma) if present, else vision500t
        const char* ra4Stock = ff_pack_has_stock(ctx, "portra400") ? "portra400" : "vision500t";
        ff_graph_desc_t d{};
        ff_graph_desc_init_default(&d);
        d.stock_id                 = ra4Stock;
        d.medium                   = FF_MEDIUM_REFLECTION_PAPER_COLOR;
        d.print_or_paper_id        = "ra4_color_paper";
        d.enable_mtf = d.enable_halation = d.enable_dir = d.enable_grain = 0;
        d.hdr_headroom = 16.0f; d.hdr_range = 1.0f;
        d.print_tone_mode          = FF_PRINT_TONE_GLOBAL;
        d.display_gamut            = FF_GAMUT_DISPLAY_P3;
        d.display_transfer         = FF_TRANSFER_LINEAR;
        d.delivery_intent          = FF_DELIVERY_SDR_BOUNDED;
        ff_still_render_result_t rrSdr{};
        EXPECT_TRUE(ff_still_render(still, inSurf, 0x1001ull, &d, nullptr, outSdr, &rrSdr) == FF_OK, "RA-4 SDR ok");
        auto sdrPx = readbackRgba16f(ctx, outSdr, kW, kH);
        d.delivery_intent            = FF_DELIVERY_HDR;
        d.print_hdr_headroom_stops   = 3.0f;
        d.print_hdr_shoulder         = 0.5f;
        d.print_hdr_specular_expand  = 0.0f;
        d.print_hdr_highlight_chroma = 0.65f;
        ff_still_render_result_t rrHdr{};
        EXPECT_TRUE(ff_still_render(still, inSurf, 0x1001ull, &d, nullptr, outHdr, &rrHdr) == FF_OK, "RA-4 HDR ok");
        auto hdrPx = readbackRgba16f(ctx, outHdr, kW, kH);
        auto sdrHi  = samplePatchMean(sdrPx, kW, 6, kPatchW, kPatchH);
        auto hdrMid = samplePatchMean(hdrPx, kW, 2, kPatchW, kPatchH);
        auto hdrP4  = samplePatchMean(hdrPx, kW, 4, kPatchW, kPatchH);
        auto hdrP5  = samplePatchMean(hdrPx, kW, 5, kPatchW, kPatchH);
        auto hdrP6  = samplePatchMean(hdrPx, kW, 6, kPatchW, kPatchH);
        std::cout << "  RA-4 Paper (" << ra4Stock << "): sdrHi=" << sdrHi[1]
                  << " hdrMid=" << hdrMid[1]
                  << " hdr(+1/+2.5/+4)=" << hdrP4[1] << "/" << hdrP5[1] << "/" << hdrP6[1] << "\n";
        EXPECT_TRUE(sdrHi[1] <= 1.01f, "RA-4 SDR bounded <= 1.0");
        EXPECT_TRUE(hdrMid[1] > 0.08f && hdrMid[1] < 0.35f, "RA-4 HDR mid-grey anchored");
        EXPECT_TRUE(hdrP6[1] > 1.35f && hdrP6[1] <= 8.05f, "RA-4 HDR highlights extend > 1.35 and <= 8.0");
        EXPECT_TRUE(hdrP6[1] > hdrP5[1] && hdrP5[1] > hdrP4[1], "RA-4 HDR highlights monotonic");
    }

    // ── Test 2: Print HDR Controls (Headroom, Shoulder, Specular Expand, Highlight Chroma) ──
    std::cout << "--- Test 2: Print HDR Control Sensitivity ---\n";
    auto renderDigitalHdr = [&](float headroom, float shoulder, float specExp, float hiChroma, ff_display_transfer_t xfer) {
        ff_graph_desc_t d{};
        ff_graph_desc_init_default(&d);
        d.stock_id                   = "vision500t";
        d.medium                     = FF_MEDIUM_DIGITAL_OUTPUT;
        d.digital_reference_style    = FF_DIGITAL_STYLE_AUTO_LEVELS;
        d.enable_mtf                 = 0;
        d.enable_halation            = 0;
        d.enable_dir                 = 0;
        d.enable_grain               = 0;
        d.hdr_headroom               = 16.0f;
        d.hdr_range                  = 1.0f;
        d.print_tone_mode            = FF_PRINT_TONE_GLOBAL;
        d.display_gamut              = (xfer == FF_TRANSFER_LINEAR) ? FF_GAMUT_DISPLAY_P3 : FF_GAMUT_REC2020;
        d.display_transfer           = xfer;
        d.delivery_intent            = FF_DELIVERY_HDR;
        d.print_hdr_headroom_stops   = headroom;
        d.print_hdr_shoulder         = shoulder;
        d.print_hdr_specular_expand  = specExp;
        d.print_hdr_highlight_chroma = hiChroma;
        ff_still_render_result_t rr{};
        EXPECT_TRUE(ff_still_render(still, inSurf, 0x1001ull, &d, nullptr, outHdr, &rr) == FF_OK, "renderDigitalHdr ok");
        return readbackRgba16f(ctx, outHdr, kW, kH);
    };

    auto h1 = renderDigitalHdr(1.0f, 0.5f, 0.0f, 0.65f, FF_TRANSFER_LINEAR);
    auto h3 = renderDigitalHdr(3.0f, 0.5f, 0.0f, 0.65f, FF_TRANSFER_LINEAR);
    auto h3Exp = renderDigitalHdr(3.0f, 0.5f, 1.5f, 0.65f, FF_TRANSFER_LINEAR);
    auto h3LowChroma  = renderDigitalHdr(3.0f, 0.5f, 0.5f, 0.0f, FF_TRANSFER_LINEAR);
    auto h3HighChroma = renderDigitalHdr(3.0f, 0.5f, 0.5f, 1.0f, FF_TRANSFER_LINEAR);

    auto p6_h1    = samplePatchMean(h1, kW, 6, kPatchW, kPatchH);
    auto p6_h3    = samplePatchMean(h3, kW, 6, kPatchW, kPatchH);
    auto p6_h3Exp = samplePatchMean(h3Exp, kW, 6, kPatchW, kPatchH);
    auto p2_h3    = samplePatchMean(h3, kW, 2, kPatchW, kPatchH);
    auto p2_h3Exp = samplePatchMean(h3Exp, kW, 2, kPatchW, kPatchH);
    auto p7_loC   = samplePatchMean(h3LowChroma, kW, 7, kPatchW, kPatchH);
    auto p7_hiC   = samplePatchMean(h3HighChroma, kW, 7, kPatchW, kPatchH);

    EXPECT_TRUE(p6_h1[1] <= 2.02f, "Headroom +1 EV stays bounded <= 2.0");
    EXPECT_TRUE(p6_h3[1] > p6_h1[1] + 0.5f, "Headroom +3 EV brighter than +1 EV");
    EXPECT_TRUE(p6_h3Exp[1] > p6_h3[1] + 0.2f, "Specular Expansion lifts HDR highlights");
    EXPECT_TRUE(std::abs(p2_h3Exp[1] - p2_h3[1]) < 0.015f, "Specular Expansion holds 0.18 mid-grey");
    float spreadLo = std::max({p7_loC[0], p7_loC[1], p7_loC[2]}) - std::min({p7_loC[0], p7_loC[1], p7_loC[2]});
    float spreadHi = std::max({p7_hiC[0], p7_hiC[1], p7_hiC[2]}) - std::min({p7_hiC[0], p7_hiC[1], p7_hiC[2]});
    EXPECT_TRUE(spreadHi > spreadLo + 0.05f, "Highlight Chroma controls color spread above diffuse white");

    // ── Test 3: BT.2408 PQ (203 nits) & BT.2100 HLG Transfer Encoding ──
    std::cout << "--- Test 3: BT.2408 PQ & BT.2100 HLG Transfer Exactness ---\n";
    auto pqPx  = renderDigitalHdr(3.0f, 0.5f, 0.5f, 0.65f, FF_TRANSFER_PQ);
    auto hlgPx = renderDigitalHdr(2.3f, 0.5f, 0.5f, 0.65f, FF_TRANSFER_HLG);
    auto pqMid  = samplePatchMean(pqPx,  kW, 2, kPatchW, kPatchH);
    auto pqHi   = samplePatchMean(pqPx,  kW, 6, kPatchW, kPatchH);
    auto hlgMid = samplePatchMean(hlgPx, kW, 2, kPatchW, kPatchH);
    auto hlgHi  = samplePatchMean(hlgPx, kW, 6, kPatchW, kPatchH);
    std::cout << "  PQ mid/hi=" << pqMid[1] << "/" << pqHi[1]
              << " HLG mid/hi=" << hlgMid[1] << "/" << hlgHi[1] << "\n";
    EXPECT_TRUE(pqMid[1] > 0.30f && pqMid[1] < 0.55f && pqHi[1] > 0.58f && pqHi[1] <= 1.0f,
                "PQ encodes 203-nit BT.2408 range cleanly");
    EXPECT_TRUE(hlgMid[1] > 0.35f && hlgMid[1] < 0.70f && hlgHi[1] > 0.74f && hlgHi[1] <= 1.0f,
                "HLG encodes BT.2100 reference white at ~0.75 with HDR headroom > 0.75");

    // ── Test 4: GPU Lightroom-Style 384-Bin SDR+HDR Histogram ──
    std::cout << "--- Test 4: GPU Lightroom-Style 384-Bin SDR+HDR Histogram ---\n";
    // Build a synthetic 64x64 RGBA16F surface with 8 equal 8x64 bands (512 px each):
    // 0: 0.0 (shadow clip), 1: 0.18, 2: 0.5, 3: 1.0 (SDR white),
    // 4: 1.414 (+0.5 EV -> bin 272), 5: 2.828 (+1.5 EV -> bin 304),
    // 6: 5.657 (+2.5 EV -> bin 336), 7: 11.314 (+3.5 EV -> bin 368, exceeds display=2.0 EV and target=3.0 EV)
    constexpr uint32_t kHW = 64u, kHH = 64u;
    const std::array<float, 8> kBandVals = {0.0f, 0.18f, 0.5f, 1.0f, 1.43f, 2.86f, 5.72f, 11.44f};
    std::vector<uint16_t> histImg(static_cast<size_t>(kHW) * kHH * 4u, 0u);
    for (uint32_t y = 0; y < kHH; ++y) {
        for (uint32_t x = 0; x < kHW; ++x) {
            float v = kBandVals[x / 8u];
            uint16_t hv = f32ToF16(v);
            size_t idx = (static_cast<size_t>(y) * kHW + x) * 4u;
            histImg[idx + 0] = hv;
            histImg[idx + 1] = hv;
            histImg[idx + 2] = hv;
            histImg[idx + 3] = f32ToF16(1.0f);
        }
    }
    ff_host_buffer_view_t histUpload{};
    histUpload.data             = histImg.data();
    histUpload.width            = kHW;
    histUpload.height           = kHH;
    histUpload.row_stride_bytes = kHW * 8u;
    histUpload.pixel_format     = FF_FMT_RGBA16_FLOAT;
    histUpload.color_space      = 2u;
    ff_surface_t histSurf = nullptr;
    EXPECT_TRUE(ff_surface_upload_host(ctx, &histUpload, &histSurf) == FF_OK && histSurf != nullptr, "upload histSurf");

    ff_hdr_histogram_t hist{};
    EXPECT_TRUE(ff_hdr_compute_histogram(ctx, histSurf, FF_GAMUT_DISPLAY_P3,
                                         3.0f, 2.0f, 1, 512u, &hist) == FF_OK,
                "ff_hdr_compute_histogram ok");
    EXPECT_TRUE(hist.valid_pixel_count == kHW * kHH, "valid_pixel_count exact");
    EXPECT_TRUE(hist.shadow_clip_rgb[0] == 512u && hist.shadow_clip_rgb[1] == 512u, "shadow clip count exact (512)");
    EXPECT_TRUE(hist.hdr_pixel_count == 4u * 512u, "hdr_pixel_count exact (4 HDR bands = 2048)");
    EXPECT_TRUE(hist.hdr_target_clip_rgb[1] == 512u, "hdr_target_clip_rgb exact (+3.5 EV band > +3.0 EV target)");
    EXPECT_TRUE(hist.display_clip_rgb[1] == 2u * 512u, "display_clip_rgb exact (+2.5 & +3.5 EV bands > +2.0 EV display)");
    EXPECT_TRUE(std::abs(hist.max_peak_linear - 11.44f) < 0.08f, "max_peak_linear accurate");
    EXPECT_TRUE(hist.luma[256 + 16] == 512u, "+0.5 EV lands on exact HDR bin 272");
    EXPECT_TRUE(hist.luma[256 + 48] == 512u, "+1.5 EV lands on exact HDR bin 304");
    EXPECT_TRUE(hist.luma[256 + 80] == 512u, "+2.5 EV lands on exact HDR bin 336");
    EXPECT_TRUE(hist.luma[256 + 112] == 512u, "+3.5 EV lands on exact HDR bin 368");

    // ── Test 5: GPU ISO 21496-1 Adaptive Preview Composite & Overlays ──
    std::cout << "--- Test 5: ISO 21496-1 Adaptive Preview Composite & Overlays ---\n";
    ff_surface_t compOut = nullptr;
    EXPECT_TRUE(ff_surface_create(ctx, kW, kH, FF_FMT_RGBA16_FLOAT,
                                  FF_USAGE_STORAGE | FF_USAGE_SAMPLED | FF_USAGE_COPY_SRC,
                                  &compOut) == FF_OK, "create compOut");
    // Ensure outSdr & outHdr hold matched SDR & HDR renders for DigitalRef v2
    {
        ff_graph_desc_t d{};
        ff_graph_desc_init_default(&d);
        d.stock_id                 = "vision500t";
        d.medium                   = FF_MEDIUM_DIGITAL_OUTPUT;
        d.digital_reference_style  = FF_DIGITAL_STYLE_AUTO_LEVELS;
        d.enable_mtf = d.enable_halation = d.enable_dir = d.enable_grain = 0;
        d.hdr_headroom = 16.0f; d.hdr_range = 1.0f;
        d.print_tone_mode = FF_PRINT_TONE_GLOBAL;
        d.display_gamut = FF_GAMUT_DISPLAY_P3;
        d.display_transfer = FF_TRANSFER_LINEAR;
        d.delivery_intent = FF_DELIVERY_SDR_BOUNDED;
        ff_still_render_result_t rr{};
        EXPECT_TRUE(ff_still_render(still, inSurf, 0x1001ull, &d, nullptr, outSdr, &rr) == FF_OK, "comp SDR");
        d.delivery_intent = FF_DELIVERY_HDR;
        d.print_hdr_headroom_stops = 3.0f;
        EXPECT_TRUE(ff_still_render(still, inSurf, 0x1001ull, &d, nullptr, outHdr, &rr) == FF_OK, "comp HDR");
    }
    auto sdrBase = readbackRgba16f(ctx, outSdr, kW, kH);
    auto hdrFull = readbackRgba16f(ctx, outHdr, kW, kH);

    ff_hdr_composite_desc_t cdescComp{};
    cdescComp.overlay_flags          = FF_HDR_OVERLAY_NONE;
    cdescComp.preview_sdr            = 1;
    cdescComp.encode_srgb            = 0;
    cdescComp.is_hdr_mode            = 1;
    cdescComp.target_headroom_stops  = 3.0f;
    cdescComp.display_headroom_stops = 3.0f;
    cdescComp.sdr_trim_ev            = 0.0f;
    cdescComp.sdr_rolloff            = 0.5f;

    // Preview SDR (weight = 0) -> bounded <= 1.0
    EXPECT_TRUE(ff_hdr_composite_preview(ctx, outHdr, outSdr, &cdescComp, compOut, nullptr) == FF_OK, "comp preview_sdr");
    auto cSdr = readbackRgba16f(ctx, compOut, kW, kH);
    auto cSdrP6 = samplePatchMean(cSdr, kW, 6, kPatchW, kPatchH);
    EXPECT_TRUE(cSdrP6[1] <= 1.01f, "Preview SDR stays <= 1.0");

    // Full Display Headroom (weight = 1) -> matches HDR
    cdescComp.preview_sdr = 0;
    cdescComp.display_headroom_stops = 3.0f;
    EXPECT_TRUE(ff_hdr_composite_preview(ctx, outHdr, outSdr, &cdescComp, compOut, nullptr) == FF_OK, "comp full hdr");
    auto cFull = readbackRgba16f(ctx, compOut, kW, kH);
    auto cFullP6 = samplePatchMean(cFull, kW, 6, kPatchW, kPatchH);
    auto hdrFullP6 = samplePatchMean(hdrFull, kW, 6, kPatchW, kPatchH);
    EXPECT_TRUE(std::abs(cFullP6[1] - hdrFullP6[1]) < 0.02f, "Full headroom matches HDR exactly");

    // Half Display Headroom (weight = 0.5) -> strictly between SDR and HDR (ISO 21496-1)
    cdescComp.display_headroom_stops = 1.5f;
    EXPECT_TRUE(ff_hdr_composite_preview(ctx, outHdr, outSdr, &cdescComp, compOut, nullptr) == FF_OK, "comp half hdr");
    auto cHalf = readbackRgba16f(ctx, compOut, kW, kH);
    auto cHalfP6 = samplePatchMean(cHalf, kW, 6, kPatchW, kPatchH);
    EXPECT_TRUE(cHalfP6[1] > cSdrP6[1] + 0.15f && cHalfP6[1] < cFullP6[1] - 0.15f,
                "ISO 21496-1 half headroom smoothly interpolates between SDR and HDR");

    // HDR Zone Overlay activates colored tint on HDR highlights
    cdescComp.overlay_flags = FF_HDR_OVERLAY_HDR_ZONES;
    EXPECT_TRUE(ff_hdr_composite_preview(ctx, outHdr, outSdr, &cdescComp, compOut, nullptr) == FF_OK, "comp zone overlay");
    auto cZone = readbackRgba16f(ctx, compOut, kW, kH);
    auto cZoneP6 = samplePatchMean(cZone, kW, 6, kPatchW, kPatchH);
    float zoneChroma = std::max({cZoneP6[0], cZoneP6[1], cZoneP6[2]}) - std::min({cZoneP6[0], cZoneP6[1], cZoneP6[2]});
    EXPECT_TRUE(zoneChroma > 0.15f, "HDR Zone Overlay visibly tints HDR highlight patch");

    ff_surface_destroy(ctx, compOut);
    ff_surface_destroy(ctx, histSurf);
    ff_surface_destroy(ctx, outHdr);
    ff_surface_destroy(ctx, outSdr);
    ff_surface_destroy(ctx, inSurf);
    ff_session_still_destroy(still);
    ff_context_destroy(ctx);

    if (g_failures == 0) {
        std::cout << "PASS: Phase 6 Print HDR Physics, PQ/HLG, Lightroom Histogram, and ISO 21496-1 Composite!\n";
        return 0;
    }
    std::cerr << "FAIL: " << g_failures << " assertions failed.\n";
    return 1;
}
