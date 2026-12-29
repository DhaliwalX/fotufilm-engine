#include "test_gpu.hpp"

#include "film/assets/pack_loader.hpp"
#include "film/assets/spectral.hpp"
#include "film/assets/status_unmix.hpp"
#include "film/compute/backend.hpp"
#include "film/core/stats_and_solvers.hpp"
#include "film/graph/render_graph.hpp"
#include "film/oracle/film_test_oracle.hpp"
#include "film/print/optical_print.hpp"
#include "film/scanner/film_scanner.hpp"
#include "golden_shipping_fotufilm.hpp"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <iostream>
#include <random>
#include <string>
#include <vector>

namespace {

using namespace film::core;
using namespace film::assets;
using namespace film::compute;
using namespace film::graph;
using namespace film::oracle;
using namespace film::print;
using namespace film::scanner;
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

float halfToFloat(uint16_t h) noexcept {
    uint32_t s = (h & 0x8000u) << 16;
    uint32_t e = (h >> 10) & 0x1Fu;
    uint32_t m = h & 0x3FFu;
    uint32_t bits = 0;
    if (e == 0) {
        if (m == 0) bits = s;
        else {
            while ((m & 0x400u) == 0) { m <<= 1; e--; }
            m &= ~0x400u;
            bits = s | ((e + 113u) << 23) | (m << 13);
        }
    } else if (e == 31) {
        bits = s | 0x7F800000u | (m << 13);
    } else {
        bits = s | ((e + 112u) << 23) | (m << 13);
    }
    float f = 0.0f;
    std::memcpy(&f, &bits, sizeof(f));
    return f;
}

GpuTextureHandle uploadColorCheckerScene(IGpuDevice& dev, uint32_t w, uint32_t h) {
    std::vector<float> pix(static_cast<size_t>(w) * h * 4, 1.0f);
    for (uint32_t y = 0; y < h; ++y) {
        for (uint32_t x = 0; x < w; ++x) {
            size_t pIdx = (x * 24u) / w;
            if (pIdx >= 24) pIdx = 23;
            const auto& rgb = kColorChecker2005Goldens[pIdx].rec2020_d65;
            size_t off = (static_cast<size_t>(y) * w + x) * 4;
            pix[off + 0] = static_cast<float>(rgb.x);
            pix[off + 1] = static_cast<float>(rgb.y);
            pix[off + 2] = static_cast<float>(rgb.z);
            pix[off + 3] = 1.0f;
        }
    }
    TextureDesc td{};
    td.width = w; td.height = h; td.depth = 1;
    td.dim = TextureDim::Tex2D;
    td.format = PixelFormat::RGBA32Float;
    td.usage = TextureUsage::Sampled | TextureUsage::CopyDst;
    td.debug_label = "CC24Scene";
    auto tex = dev.createTexture(td);
    dev.uploadTexture2D(tex, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(pix.data()), pix.size() * sizeof(float)), w * 16);
    return tex;
}

std::array<Vec3d, 24> readbackLinearRec2020Patches(IGpuDevice& dev, GpuTextureHandle texRGBA16F, uint32_t w, uint32_t h) {
    std::vector<uint16_t> raw(static_cast<size_t>(w) * h * 4);
    dev.readbackTexture2D(texRGBA16F, std::span<uint8_t>(reinterpret_cast<uint8_t*>(raw.data()), raw.size() * sizeof(uint16_t)), w * 8);
    std::array<Vec3d, 24> out{};
    uint32_t y = h / 2;
    for (uint32_t i = 0; i < 24; ++i) {
        uint32_t x = (i * w) / 24 + (w / 48);
        size_t off = (static_cast<size_t>(y) * w + x) * 4;
        out[i] = {halfToFloat(raw[off + 0]), halfToFloat(raw[off + 1]), halfToFloat(raw[off + 2])};
    }
    return out;
}

// Helper to create a clean DevelopedFilm texture via FilmEngineRuntime (spatial effects off for exact pointwise oracle parity)
DevelopedFilm simulateCleanFilm(FilmEngineRuntime& rt, IGpuDevice& dev, GpuTextureHandle sceneTex,
                                const std::string& stockId, uint32_t w, uint32_t h, bool enableDir)
{
    auto dummyOut = dev.createTexture({w, h, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                       TextureUsage::RenderTarget | TextureUsage::CopySrc, "SimDummyOut"});
    RenderRequest req{};
    req.scene_tex           = sceneTex;
    req.scene_content_hash  = 0x2222ull ^ std::hash<std::string>{}(stockId);
    req.simulate.stock_id   = stockId;
    req.simulate.enable_mtf      = false;
    req.simulate.enable_halation = false;
    req.simulate.enable_dir      = enableDir;
    req.simulate.enable_grain    = false;
    req.medium              = OutputMediumKind::DirectView;
    req.target_tex          = dummyOut;
    auto rr = rt.renderStill(req);
    dev.destroyTexture(dummyOut);
    EXPECT_TRUE(rr.ok && rr.developed.density_tex.valid(), "simulateCleanFilm succeeded");
    return rr.developed;
}

void testFilmStatsAndOutputSolvers(IGpuDevice& dev, FilmEngineRuntime& rt, OpticalPrintPipeline& printPipe,
                                   const AssetPackView& pack)
{
    std::cout << "--- Test 1: GPU Proxy FilmStats Reducer & Stateless OutputSolvers ---\n";
    constexpr uint32_t W = 96, H = 32;
    auto scene = uploadColorCheckerScene(dev, W, H);
    auto dev500 = simulateCleanFilm(rt, dev, scene, "vision500t", W, H, true);

    FilmStats fullStats{}, cropStats{};
    EXPECT_TRUE(printPipe.computeFilmStats(dev500, fullStats), "computeFilmStats full frame (RGBA16Uint)");
    EXPECT_TRUE(fullStats.valid_pixel_count == W * H, "exact valid_pixel_count == W*H");
    EXPECT_TRUE(fullStats.total_pixel_count == W * H, "exact total_pixel_count == W*H");

    uint64_t histSum = 0;
    for (uint32_t c : fullStats.histogram[1]) histSum += c;
    EXPECT_TRUE(histSum == W * H, "green histogram sum == exact pixel count");
    EXPECT_TRUE(fullStats.p05_d[1] < fullStats.p50_d[1] && fullStats.p50_d[1] < fullStats.p95_d[1],
                "quantiles strictly ordered p05 < p50 < p95");

    EXPECT_TRUE(printPipe.computeFilmStats(dev500, cropStats, 8, 4, W - 8, H - 4), "computeFilmStats cropped valid_rect");
    EXPECT_TRUE(cropStats.valid_pixel_count == (W - 16) * (H - 8), "cropped valid_pixel_count exact");

    // Mono R32F FilmStats
    auto devHp5 = simulateCleanFilm(rt, dev, scene, "hp5plus400", W, H, false);
    FilmStats monoStats{};
    EXPECT_TRUE(printPipe.computeFilmStats(devHp5, monoStats), "computeFilmStats Mono R32Float");
    EXPECT_TRUE(monoStats.valid_pixel_count == W * H, "mono valid_pixel_count == W*H");
    EXPECT_NEAR(monoStats.mean_d[0], monoStats.mean_d[1], 1e-5, "mono stats mirrored across channels");

    // OutputSolvers: KnownCalibrated vs UnknownUncalibrated exposure policy!
    auto v500 = pack.resolveFilmStock("vision500t");
    EXPECT_TRUE(v500.has_value(), "resolve vision500t for solver tests");
    FilmStats darkStats = fullStats;
    for (int c = 0; c < 3; ++c) darkStats.p50_d[c] = v500->material->nominal_midgrey_d[c] - 0.35f; // 1.8 stops dark

    MediumSolverControls ctrlKnown{};
    ctrlKnown.kind = SolverMediumKind::TransmissionPrint;
    OutputSolvers::solveAutoExposure(darkStats, *v500->material, ExposureReference::KnownCalibrated, false, ctrlKnown);
    EXPECT_NEAR(ctrlKnown.print_exposure_ev, 0.0, 1e-6, "KnownCalibrated holds 0 EV on dark scene (zero auto-drift)");

    MediumSolverControls ctrlScan{};
    ctrlScan.kind = SolverMediumKind::TransmissionPrint;
    OutputSolvers::solveAutoExposure(darkStats, *v500->material, ExposureReference::UnknownUncalibrated, false, ctrlScan);
    EXPECT_TRUE(std::abs(ctrlScan.print_exposure_ev) > 0.5f, "UnknownUncalibrated meters p50_d onto mid-grey");

    // solvePickNeutral anchors Green while neutralizing Red/Blue cast
    std::array<float, 3> castSample = {
        v500->material->nominal_midgrey_d[0] + 0.18f,
        v500->material->nominal_midgrey_d[1],
        v500->material->nominal_midgrey_d[2] - 0.14f
    };
    MediumSolverControls ctrlPick{};
    ctrlPick.kind = SolverMediumKind::TransmissionPrint;
    OutputSolvers::solvePickNeutral(castSample, *v500->material, ctrlPick);
    EXPECT_NEAR(ctrlPick.printer_lights_rgb[1], 25.0, 1e-4, "solvePickNeutral keeps Green printer light anchored at 25");
    EXPECT_TRUE(ctrlPick.printer_lights_rgb[0] > 25.5f && ctrlPick.printer_lights_rgb[2] < 24.5f,
                "solvePickNeutral corrects opposing R/B cast");

    // transferIntent across TransmissionPrint -> ReflectionPaper -> DigitalOutput
    auto asPaper = OutputSolvers::transferIntent(ctrlPick, SolverMediumKind::ReflectionPaper, *v500->material);
    auto asDig   = OutputSolvers::transferIntent(asPaper,  SolverMediumKind::DigitalOutput,   *v500->material);
    EXPECT_TRUE(asPaper.kind == SolverMediumKind::ReflectionPaper && asDig.kind == SolverMediumKind::DigitalOutput,
                "transferIntent targets requested medium");
    EXPECT_TRUE(std::abs(asDig.digital_cmy_balance[0] - asDig.digital_cmy_balance[2]) > 0.1f,
                "transferIntent carries non-zero color balance intent across mediums");

    // Non-multiple-of-16 FilmStats (100x37) for BOTH Color RGBA16Uint AND Mono R32Float (zero dropped pixels!)
    {
        constexpr uint32_t OW = 100, OH = 37;
        std::vector<float> oddPix(OW * OH * 4, 1.0f);
        for (uint32_t y = 0; y < OH; ++y) {
            for (uint32_t x = 0; x < OW; ++x) {
                size_t o = (static_cast<size_t>(y) * OW + x) * 4;
                if (x >= (OW * 4) / 5) {
                    // Bright HDR highlight strip (+4.3 EV) to exercise > 1.3 D mono histogram range
                    oddPix[o + 0] = 3.6f; oddPix[o + 1] = 3.6f; oddPix[o + 2] = 3.6f;
                } else {
                    size_t pidx = (x * 24u) / ((OW * 4) / 5);
                    if (pidx >= 24) pidx = 23;
                    const auto& c = kColorChecker2005Goldens[pidx].rec2020_d65;
                    oddPix[o + 0] = static_cast<float>(c.x);
                    oddPix[o + 1] = static_cast<float>(c.y);
                    oddPix[o + 2] = static_cast<float>(c.z);
                }
            }
        }
        auto oddScene = dev.createTexture({OW, OH, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                           TextureUsage::Sampled | TextureUsage::CopyDst, "OddScene100x37"});
        dev.uploadTexture2D(oddScene, {reinterpret_cast<const uint8_t*>(oddPix.data()), oddPix.size() * 4}, OW * 16);

        FilmStats oc{}, om{};
        auto oddColor = simulateCleanFilm(rt, dev, oddScene, "vision500t", OW, OH, true);
        EXPECT_TRUE(printPipe.computeFilmStats(oddColor, oc), "100x37 color FilmStats succeeded");
        auto oddMono  = simulateCleanFilm(rt, dev, oddScene, "hp5plus400", OW, OH, false);
        EXPECT_TRUE(printPipe.computeFilmStats(oddMono,  om), "100x37 mono FilmStats succeeded");
        uint64_t sumC = 0, sumM = 0;
        for (uint32_t b : oc.histogram[1]) sumC += b;
        for (uint32_t b : om.histogram[0]) sumM += b;
        EXPECT_TRUE(oc.valid_pixel_count == OW * OH && sumC == OW * OH, "100x37 color FilmStats zero dropped pixels");
        EXPECT_TRUE(om.valid_pixel_count == OW * OH && sumM == OW * OH, "100x37 mono FilmStats zero dropped pixels");
        // Mono high-density check: bright highlight strip must push p95 > 1.30 D (NOT clipped at 1.0 D!)
        EXPECT_TRUE(om.p95_d[0] > 1.30f, "Mono FilmStats spans full [-0.34, 4.76] D (p95 > 1.30 D, unclipped!)");
        EXPECT_TRUE(oc.log_mean_d[1] > 0.0f && om.log_mean_d[0] > 0.0f, "FilmStats populates log_mean_d");
        dev.destroyTexture(oddScene);
    }

    // End-to-end RENDERED OutputSolvers verification (DigitalOutput auto-exposure + RA-4 PickNeutral idempotence + transferIntent!)
    {
        constexpr uint32_t SW = 32, SH = 32;
        std::vector<float> darkGrey(SW * SH * 4, 1.0f);
        float yDark = 0.18f * std::pow(2.0f, -2.0f); // -2 EV underexposed 18% grey
        for (size_t i = 0; i < SW * SH; ++i) {
            darkGrey[i * 4 + 0] = yDark; darkGrey[i * 4 + 1] = yDark; darkGrey[i * 4 + 2] = yDark;
        }
        auto darkTex = dev.createTexture({SW, SH, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                          TextureUsage::Sampled | TextureUsage::CopyDst, "SolverDarkIn"});
        dev.uploadTexture2D(darkTex, {reinterpret_cast<const uint8_t*>(darkGrey.data()), darkGrey.size() * 4}, SW * 16);
        auto darkOut = dev.createTexture({SW, SH, 1, PixelFormat::RGBA16Float, TextureDim::Tex2D,
                                          TextureUsage::RenderTarget | TextureUsage::CopySrc, "SolverDarkOut"});
        auto darkDev = simulateCleanFilm(rt, dev, darkTex, "vision500t", SW, SH, true);
        FilmStats darkSt{};
        EXPECT_TRUE(printPipe.computeFilmStats(darkDev, darkSt), "dark frame stats");

        MediumSolverControls digCtrl{};
        digCtrl.kind = SolverMediumKind::DigitalOutput;
        OutputSolvers::solveAutoExposure(darkSt, *v500->material, ExposureReference::UnknownUncalibrated, false, digCtrl);

        RenderRequest dReq{};
        dReq.medium = OutputMediumKind::DigitalOutput;
        dReq.digital_output.exposure_ev = digCtrl.digital_exposure_ev;
        dReq.display.gamut = DisplayGamut::Rec2020; dReq.display.transfer = DisplayTransfer::Linear;
        bool uf = false; double gms = 0.0;
        EXPECT_TRUE(rt.deliverDevelopedFilm(darkDev, dReq, SW, SH, 0, 0, darkOut, uf, gms), "rendered solved DigitalOutput");
        auto digP = readbackLinearRec2020Patches(dev, darkOut, SW, SH);
        auto digLab = xyzToLabD65(toVec3d(rec2020ToXYZ({digP[12].x, digP[12].y, digP[12].z})));
        EXPECT_TRUE(digLab.L > 44.0 && digLab.L < 56.0, "DigitalOutput auto-exposure restores -2 EV scene to L* ~ 50");

        // RA-4 solvePickNeutral idempotence & exact 0.003 CC scale!
        std::array<float, 3> warmSample = {
            v500->material->nominal_midgrey_d[0] + 0.15f,
            v500->material->nominal_midgrey_d[1],
            v500->material->nominal_midgrey_d[2] - 0.12f
        };
        MediumSolverControls raCtrl{};
        raCtrl.kind = SolverMediumKind::ReflectionPaper;
        OutputSolvers::solvePickNeutral(warmSample, *v500->material, raCtrl);
        float ev1 = raCtrl.paper_exposure_ev;
        auto cmy1 = raCtrl.dichroic_cmy;
        OutputSolvers::solvePickNeutral(warmSample, *v500->material, raCtrl);
        OutputSolvers::solvePickNeutral(warmSample, *v500->material, raCtrl);
        EXPECT_NEAR(raCtrl.paper_exposure_ev, ev1, 1e-5, "RA-4 solvePickNeutral exposure is strictly idempotent across repeat calls");
        EXPECT_NEAR(raCtrl.dichroic_cmy[0], cmy1[0], 1e-4, "RA-4 solvePickNeutral CMY is strictly idempotent");

        // transferIntent direction: darker TransmissionPrint -> darker DigitalOutput (same sign!)
        MediumSolverControls tpDark{};
        tpDark.kind = SolverMediumKind::TransmissionPrint;
        tpDark.print_exposure_ev = 1.0f; // +1 EV more light on positive print = DARKER print!
        auto digFromDark = OutputSolvers::transferIntent(tpDark, SolverMediumKind::DigitalOutput, *v500->material);
        EXPECT_TRUE(digFromDark.digital_exposure_ev < -0.5f, "transferIntent maps darker TransmissionPrint to darker DigitalOutput");

        // B1: Reversal film (Provia 100F) rendered OutputSolvers verification (DigitalOutput + Ilfochrome when present)!
        if (auto provia = pack.resolveFilmStock("provia100f"); provia && provia->material) {
            auto makeUniformTex = [&](float r, float g, float b, const char* lbl) {
                std::vector<float> buf(SW * SH * 4, 1.0f);
                for (size_t i = 0; i < SW * SH; ++i) { buf[i*4+0]=r; buf[i*4+1]=g; buf[i*4+2]=b; }
                auto t = dev.createTexture({SW, SH, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                            TextureUsage::Sampled | TextureUsage::CopyDst, lbl});
                dev.uploadTexture2D(t, {reinterpret_cast<const uint8_t*>(buf.data()), buf.size() * 4}, SW * 16);
                return t;
            };
            auto evalLCh = [&](GpuTextureHandle t) {
                auto p = readbackLinearRec2020Patches(dev, t, SW, SH);
                auto lab = xyzToLabD65(toVec3d(rec2020ToXYZ({p[12].x, p[12].y, p[12].z})));
                double C = std::sqrt(lab.a * lab.a + lab.b * lab.b);
                return std::pair<double, double>{lab.L, C};
            };

            // Provia -2 EV and +1 EV -> DigitalOutput auto-exposure using default nominal_gamma (auto from material!)
            for (float evOff : {-2.0f, +1.0f}) {
                float y = 0.18f * std::pow(2.0f, evOff);
                auto tIn = makeUniformTex(y, y, y, "ProviaEvIn");
                auto dProv = simulateCleanFilm(rt, dev, tIn, "provia100f", SW, SH, true);
                FilmStats stP{};
                EXPECT_TRUE(printPipe.computeFilmStats(dProv, stP), "Provia stats");
                MediumSolverControls cDig{};
                cDig.kind = SolverMediumKind::DigitalOutput;
                OutputSolvers::solveAutoExposure(stP, *provia->material, ExposureReference::UnknownUncalibrated, false, cDig);

                RenderRequest rDig{};
                rDig.medium = OutputMediumKind::DigitalOutput;
                rDig.digital_output.exposure_ev = cDig.digital_exposure_ev;
                rDig.display.gamut = DisplayGamut::Rec2020; rDig.display.transfer = DisplayTransfer::Linear;
                bool uf2 = false; double gms2 = 0.0;
                EXPECT_TRUE(rt.deliverDevelopedFilm(dProv, rDig, SW, SH, 0, 0, darkOut, uf2, gms2), "Provia Digital solved");
                auto [Lsol, Csol] = evalLCh(darkOut);
                EXPECT_TRUE(Lsol > 44.0 && Lsol < 55.0, "B1: Provia DigitalOutput auto-exposure restores mid-grey L* ~ 49");
                dev.destroyTexture(tIn);
            }

            // Provia tinted scene -> DigitalOutput pick-neutral (default nominal_gamma!) MUST drop C* strictly
            {
                auto tCast = makeUniformTex(0.24f, 0.18f, 0.13f, "ProviaCastIn");
                auto dCast = simulateCleanFilm(rt, dev, tCast, "provia100f", SW, SH, true);
                FilmStats stC{};
                EXPECT_TRUE(printPipe.computeFilmStats(dCast, stC), "Provia cast stats");

                RenderRequest rDig{};
                rDig.medium = OutputMediumKind::DigitalOutput;
                rDig.display.gamut = DisplayGamut::Rec2020; rDig.display.transfer = DisplayTransfer::Linear;
                bool uf2 = false; double gms2 = 0.0;
                EXPECT_TRUE(rt.deliverDevelopedFilm(dCast, rDig, SW, SH, 0, 0, darkOut, uf2, gms2), "Provia Digital base cast");
                auto [Lbase, Cbase] = evalLCh(darkOut);

                MediumSolverControls cPick{};
                cPick.kind = SolverMediumKind::DigitalOutput;
                OutputSolvers::solvePickNeutral({stC.p50_d[0], stC.p50_d[1], stC.p50_d[2]}, *provia->material, cPick);
                rDig.digital_output.cmy_balance_stops = cPick.digital_cmy_balance;
                EXPECT_TRUE(rt.deliverDevelopedFilm(dCast, rDig, SW, SH, 0, 0, darkOut, uf2, gms2), "Provia Digital pick-neutral");
                auto [Lfix, Cfix] = evalLCh(darkOut);
                EXPECT_TRUE(Cbase > 5.0 && Cfix < Cbase * 0.50, "B1: Provia DigitalOutput solvePickNeutral reduces chroma > 50%");
                dev.destroyTexture(tCast);
            }

            // B1a: Negative stock (portra400) -> Vision 2383 / Ektacolor Edge / Endura Premier / Crystal Archive auto-exposure
            if (auto portra = pack.resolveFilmStock("portra400"); portra && portra->material) {
                if (auto p2383 = pack.resolveTransmissionPrint("vision2383")) {
                    TransmissionPrintConfig tc{};
                    tc.print_id = "vision2383";
                    tc.display.gamut = DisplayGamut::Rec2020; tc.display.transfer = DisplayTransfer::Linear;
                    auto prof2383 = makeSolverMediumProfile(*portra->material, *p2383, tc);
                    auto t0 = makeUniformTex(0.18f, 0.18f, 0.18f, "Portra0");
                    auto d0 = simulateCleanFilm(rt, dev, t0, "portra400", SW, SH, true);
                    EXPECT_TRUE(printPipe.renderTransmissionPrintFast(d0, tc, darkOut).ok, "Portra 2383 ref");
                    double L0 = evalLCh(darkOut).first;
                    dev.destroyTexture(t0);
                    for (float evOff : {-2.0f, -1.0f, +1.0f, +2.0f}) {
                        float y = 0.18f * std::pow(2.0f, evOff);
                        auto tIn = makeUniformTex(y, y, y, "PortraEv");
                        auto dP = simulateCleanFilm(rt, dev, tIn, "portra400", SW, SH, true);
                        FilmStats stP{};
                        EXPECT_TRUE(printPipe.computeFilmStats(dP, stP), "Portra stats");
                        MediumSolverControls cPr{};
                        cPr.kind = SolverMediumKind::TransmissionPrint;
                        OutputSolvers::solveAutoExposure(stP, *portra->material, ExposureReference::UnknownUncalibrated,
                                                         false, cPr, 0.0f, &prof2383);
                        tc.print_exposure_ev = cPr.print_exposure_ev;
                        EXPECT_TRUE(printPipe.renderTransmissionPrintFast(dP, tc, darkOut).ok, "Portra 2383 solved");
                        double Lsol = evalLCh(darkOut).first;
                        EXPECT_TRUE(std::abs(Lsol - L0) < 2.5, "B1a: Portra 400 -> 2383 auto-exposure within 2.5 L*");
                        dev.destroyTexture(tIn);
                    }
                }
                for (const char* pid : {"ektacolor-edge", "endura-premier", "crystal-archive"}) {
                    if (auto pap = pack.resolveReflectionPaper(pid)) {
                        ReflectionPaperColorConfig pc{};
                        pc.paper_id = pid;
                        pc.display.gamut = DisplayGamut::Rec2020; pc.display.transfer = DisplayTransfer::Linear;
                        auto profPap = makeSolverMediumProfile(*pap, pc);
                        auto t0 = makeUniformTex(0.18f, 0.18f, 0.18f, "PortraPap0");
                        auto d0 = simulateCleanFilm(rt, dev, t0, "portra400", SW, SH, true);
                        EXPECT_TRUE(printPipe.renderReflectionPaperColorFast(d0, pc, darkOut).ok, "Portra paper ref");
                        double L0 = evalLCh(darkOut).first;
                        dev.destroyTexture(t0);
                        for (float evOff : {-2.0f, +2.0f}) {
                            float y = 0.18f * std::pow(2.0f, evOff);
                            auto tIn = makeUniformTex(y, y, y, "PortraPapEv");
                            auto dP = simulateCleanFilm(rt, dev, tIn, "portra400", SW, SH, true);
                            FilmStats stP{};
                            EXPECT_TRUE(printPipe.computeFilmStats(dP, stP), "Portra paper stats");
                            MediumSolverControls cPap{};
                            cPap.kind = SolverMediumKind::ReflectionPaper;
                            OutputSolvers::solveAutoExposure(stP, *portra->material, ExposureReference::UnknownUncalibrated,
                                                             false, cPap, 0.0f, &profPap);
                            pc.exposure_ev = cPap.paper_exposure_ev;
                            EXPECT_TRUE(printPipe.renderReflectionPaperColorFast(dP, pc, darkOut).ok, "Portra paper solved");
                            double Lsol = evalLCh(darkOut).first;
                            EXPECT_TRUE(std::abs(Lsol - L0) < 2.5, "B1a: Portra 400 -> paper auto-exposure within 2.5 L*");
                            dev.destroyTexture(tIn);
                        }
                    }
                }
            } else {
                std::cout << "  [SKIP] portra400 not in pack; skipping Portra 400 print auto-exposure suite\n";
            }

            // B1b (TransmissionPrint profile): transferIntent with makeSolverMediumProfile on 500T & Portra -> 2383 (both directions!)
            if (auto p2383 = pack.resolveTransmissionPrint("vision2383")) {
                for (const char* negId : {"vision500t", "portra400"}) {
                    auto negOpt = pack.resolveFilmStock(negId);
                    if (!negOpt || !negOpt->material) continue;
                    TransmissionPrintConfig tcBase{};
                    tcBase.print_id = "vision2383";
                    tcBase.display.gamut = DisplayGamut::Rec2020; tcBase.display.transfer = DisplayTransfer::Linear;
                    auto prof2383 = makeSolverMediumProfile(*negOpt->material, *p2383, tcBase);
                    EXPECT_TRUE(prof2383.medium_polarity == FilmPolarity::Negative,
                                "B1b: TransmissionPrint profile polarity inferred as negative-working from rising H&D curve");

                    auto tMid = makeUniformTex(0.18f, 0.18f, 0.18f, "Neg2383TrMid");
                    auto dMid = simulateCleanFilm(rt, dev, tMid, negId, SW, SH, true);
                    EXPECT_TRUE(printPipe.renderTransmissionPrintFast(dMid, tcBase, darkOut).ok, "Neg 2383 base");
                    auto basePx = readbackLinearRec2020Patches(dev, darkOut, SW, SH)[12];
                    auto baseLab = xyzToLabD65(toVec3d(rec2020ToXYZ({basePx.x, basePx.y, basePx.z})));

                    MediumSolverControls digBright{};
                    digBright.kind = SolverMediumKind::DigitalOutput;
                    digBright.digital_exposure_ev = +1.0f;
                    auto to2383Bright = OutputSolvers::transferIntent(digBright, SolverMediumKind::TransmissionPrint,
                                                                      *negOpt->material, nullptr, &prof2383);
                    TransmissionPrintConfig tcBr = tcBase;
                    tcBr.print_exposure_ev  = to2383Bright.print_exposure_ev;
                    tcBr.printer_lights_rgb = to2383Bright.printer_lights_rgb;
                    EXPECT_TRUE(printPipe.renderTransmissionPrintFast(dMid, tcBr, darkOut).ok, "Neg 2383 +1EV transfer w/ profile");
                    auto brPx = readbackLinearRec2020Patches(dev, darkOut, SW, SH)[12];
                    auto brLab = xyzToLabD65(toVec3d(rec2020ToXYZ({brPx.x, brPx.y, brPx.z})));
                    EXPECT_TRUE(brLab.L > baseLab.L + 10.0,
                                "B1b: DigitalOutput +1 EV with 2383 SolverMediumProfile transfers to BRIGHTER 2383 print");

                    MediumSolverControls digRed{};
                    digRed.kind = SolverMediumKind::DigitalOutput;
                    digRed.digital_cmy_balance = {+0.5f, 0.0f, 0.0f};
                    auto to2383Red = OutputSolvers::transferIntent(digRed, SolverMediumKind::TransmissionPrint,
                                                                   *negOpt->material, nullptr, &prof2383);
                    TransmissionPrintConfig tcRd = tcBase;
                    tcRd.print_exposure_ev  = to2383Red.print_exposure_ev;
                    tcRd.printer_lights_rgb = to2383Red.printer_lights_rgb;
                    EXPECT_TRUE(printPipe.renderTransmissionPrintFast(dMid, tcRd, darkOut).ok, "Neg 2383 +red transfer w/ profile");
                    auto rdPx = readbackLinearRec2020Patches(dev, darkOut, SW, SH)[12];
                    auto rdLab = xyzToLabD65(toVec3d(rec2020ToXYZ({rdPx.x, rdPx.y, rdPx.z})));
                    EXPECT_TRUE(rdLab.a > baseLab.a + 5.0,
                                "B1b: DigitalOutput +0.5 red with 2383 SolverMediumProfile transfers to REDDER 2383 print");

                    // Reverse direction: +1 EV more printer light (darker print) maps to NEGATIVE digital_exposure_ev!
                    MediumSolverControls prDark{};
                    prDark.kind = SolverMediumKind::TransmissionPrint;
                    prDark.print_exposure_ev = +1.0f;
                    auto toDig = OutputSolvers::transferIntent(prDark, SolverMediumKind::DigitalOutput,
                                                               *negOpt->material, &prof2383, nullptr);
                    EXPECT_TRUE(toDig.digital_exposure_ev < -0.5f,
                                "B1b: 2383 +1 EV with from_medium profile maps to darker DigitalOutput (-EV)");
                    dev.destroyTexture(tMid);
                }
            }

            // B1a + B1b: Reversal slides (Provia, Velvia 50, E100, Kodachrome 64) -> Ilfochrome CPS.1K auto-exp, pick-neutral & transferIntent!
            if (auto ilfo = pack.resolveReflectionPaper("ilfochrome-cps-1k")) {
                ReflectionPaperColorConfig pRef{};
                pRef.paper_id = "ilfochrome-cps-1k";
                pRef.display.gamut = DisplayGamut::Rec2020; pRef.display.transfer = DisplayTransfer::Linear;
                auto profIlfo = makeSolverMediumProfile(*ilfo, pRef);
                EXPECT_TRUE(profIlfo.medium_polarity == FilmPolarity::Positive, "B1b: Ilfochrome detected as positive-working");

                for (const char* revId : {"provia100f", "velvia50", "ektachromee100", "kodachrome64"}) {
                    auto revOpt = pack.resolveFilmStock(revId);
                    if (!revOpt || !revOpt->material) continue;
                    auto t0 = makeUniformTex(0.18f, 0.18f, 0.18f, "RevIlfo0");
                    auto d0 = simulateCleanFilm(rt, dev, t0, revId, SW, SH, true);
                    ReflectionPaperColorConfig pc0 = pRef;
                    EXPECT_TRUE(printPipe.renderReflectionPaperColorFast(d0, pc0, darkOut).ok, "Rev Ilfo 0 EV");
                    double L0 = evalLCh(darkOut).first;
                    dev.destroyTexture(t0);

                    for (float evOff : {-2.0f, -1.0f, +1.0f}) {
                        float y = 0.18f * std::pow(2.0f, evOff);
                        auto tIn = makeUniformTex(y, y, y, "RevIlfoEv");
                        auto dRev = simulateCleanFilm(rt, dev, tIn, revId, SW, SH, true);
                        FilmStats stR{};
                        EXPECT_TRUE(printPipe.computeFilmStats(dRev, stR), "Rev Ilfo stats");
                        MediumSolverControls cPap{};
                        cPap.kind = SolverMediumKind::ReflectionPaper;
                        OutputSolvers::solveAutoExposure(stR, *revOpt->material, ExposureReference::UnknownUncalibrated,
                                                         false, cPap, 0.0f, &profIlfo);
                        ReflectionPaperColorConfig pc = pRef;
                        pc.exposure_ev = cPap.paper_exposure_ev;
                        EXPECT_TRUE(printPipe.renderReflectionPaperColorFast(dRev, pc, darkOut).ok, "Rev Ilfo solved");
                        double Lsol = evalLCh(darkOut).first;
                        double tol = (std::abs(evOff) <= 1.1f) ? 2.5 : 4.5;
                        EXPECT_TRUE(std::abs(Lsol - L0) < tol, "B1a: Reversal -> Ilfochrome auto-exposure matches target L*");
                        dev.destroyTexture(tIn);
                    }
                }

                // Provia pick-neutral on Ilfochrome using exact target receiver
                {
                    auto tCast = makeUniformTex(0.24f, 0.18f, 0.13f, "ProviaIlfoCastIn");
                    auto dCast = simulateCleanFilm(rt, dev, tCast, "provia100f", SW, SH, true);
                    FilmStats stC{};
                    EXPECT_TRUE(printPipe.computeFilmStats(dCast, stC), "Provia Ilfo cast stats");
                    ReflectionPaperColorConfig pCfg = pRef;
                    EXPECT_TRUE(printPipe.renderReflectionPaperColorFast(dCast, pCfg, darkOut).ok, "Provia Ilfo base cast");
                    auto [Lbase, Cbase] = evalLCh(darkOut);

                    MediumSolverControls cPick{};
                    cPick.kind = SolverMediumKind::ReflectionPaper;
                    OutputSolvers::solvePickNeutral({stC.p50_d[0], stC.p50_d[1], stC.p50_d[2]}, *provia->material, cPick, 0.0f, &profIlfo);
                    pCfg.exposure_ev  = cPick.paper_exposure_ev;
                    pCfg.dichroic_cmy = cPick.dichroic_cmy;
                    EXPECT_TRUE(printPipe.renderReflectionPaperColorFast(dCast, pCfg, darkOut).ok, "Provia Ilfo pick-neutral");
                    auto [Lfix, Cfix] = evalLCh(darkOut);
                    EXPECT_TRUE(Cbase > 5.0 && Cfix < 2.0, "B1a: Provia Ilfochrome solvePickNeutral eliminates color cast (< 2 C*)");
                    dev.destroyTexture(tCast);
                }

                // B1b: transferIntent DigitalOutput -> Ilfochrome MUST preserve positive brightness & red shift signs!
                {
                    auto tMid = makeUniformTex(0.18f, 0.18f, 0.18f, "ProviaTrMid");
                    auto dMid = simulateCleanFilm(rt, dev, tMid, "provia100f", SW, SH, true);
                    ReflectionPaperColorConfig pBase = pRef;
                    EXPECT_TRUE(printPipe.renderReflectionPaperColorFast(dMid, pBase, darkOut).ok, "Provia Ilfo base");
                    auto pBaseLab = xyzToLabD65(toVec3d(rec2020ToXYZ({
                        readbackLinearRec2020Patches(dev, darkOut, SW, SH)[12].x,
                        readbackLinearRec2020Patches(dev, darkOut, SW, SH)[12].y,
                        readbackLinearRec2020Patches(dev, darkOut, SW, SH)[12].z
                    })));

                    MediumSolverControls digBright{};
                    digBright.kind = SolverMediumKind::DigitalOutput;
                    digBright.digital_exposure_ev = +1.0f;
                    auto toIlfoBright = OutputSolvers::transferIntent(digBright, SolverMediumKind::ReflectionPaper, *provia->material);
                    ReflectionPaperColorConfig pBr = pRef;
                    pBr.exposure_ev = toIlfoBright.paper_exposure_ev;
                    pBr.dichroic_cmy = toIlfoBright.dichroic_cmy;
                    EXPECT_TRUE(printPipe.renderReflectionPaperColorFast(dMid, pBr, darkOut).ok, "Provia Ilfo +1EV transfer");
                    auto brPx = readbackLinearRec2020Patches(dev, darkOut, SW, SH)[12];
                    auto brLab = xyzToLabD65(toVec3d(rec2020ToXYZ({brPx.x, brPx.y, brPx.z})));
                    EXPECT_TRUE(brLab.L > pBaseLab.L + 10.0, "B1b: Provia DigitalOutput +1 EV transfers to BRIGHTER Ilfochrome print");

                    MediumSolverControls digRed{};
                    digRed.kind = SolverMediumKind::DigitalOutput;
                    digRed.digital_cmy_balance = {+0.5f, 0.0f, 0.0f};
                    auto toIlfoRed = OutputSolvers::transferIntent(digRed, SolverMediumKind::ReflectionPaper, *provia->material);
                    ReflectionPaperColorConfig pRd = pRef;
                    pRd.exposure_ev = toIlfoRed.paper_exposure_ev;
                    pRd.dichroic_cmy = toIlfoRed.dichroic_cmy;
                    EXPECT_TRUE(printPipe.renderReflectionPaperColorFast(dMid, pRd, darkOut).ok, "Provia Ilfo +red transfer");
                    auto rdPx = readbackLinearRec2020Patches(dev, darkOut, SW, SH)[12];
                    auto rdLab = xyzToLabD65(toVec3d(rec2020ToXYZ({rdPx.x, rdPx.y, rdPx.z})));
                    EXPECT_TRUE(rdLab.a > pBaseLab.a + 5.0, "B1b: Provia DigitalOutput +0.5 red transfers to REDDER Ilfochrome print");

                    // Exact round-trip DigitalOutput -> Ilfochrome -> DigitalOutput
                    auto rtBack = OutputSolvers::transferIntent(toIlfoRed, SolverMediumKind::DigitalOutput, *provia->material);
                    EXPECT_TRUE(std::abs(rtBack.digital_cmy_balance[0] - 0.5f) < 0.02f &&
                                std::abs(rtBack.digital_exposure_ev) < 0.02f,
                                "B1b: Provia DigitalOutput <-> Ilfochrome transferIntent round-trips accurately");
                    dev.destroyTexture(tMid);
                }
            } else {
                std::cout << "  [SKIP] ilfochrome-cps-1k not in pack; skipping Ilfochrome reversal suite\n";
            }

            // Generic E6 slide gamma matches shader default (1.85) so auto-exposure does not over-correct
            {
                auto genSlide = buildGenericFilmMaterial(GenericFilmFamily::ColorReversalSlide);
                EXPECT_TRUE(genSlide && std::abs(genSlide->nominal_midtone_gamma - 1.85f) < 1e-4f,
                            "Generic E6 slide sets nominal_midtone_gamma = 1.85 matching DigitalOutput shader");
            }
        }

        dev.destroyTexture(darkTex);
        dev.destroyTexture(darkOut);
    }

    dev.destroyTexture(scene);
    std::cout << "  [PASS] GPU FilmStats U16/Mono exact (" << fullStats.valid_pixel_count
              << " px, p50G=" << fullStats.p50_d[1] << " D), Known vs Scan auto-exp ("
              << ctrlKnown.print_exposure_ev << " vs " << ctrlScan.print_exposure_ev << " EV), PickNeutral & transferIntent verified\n";
}

void testTransmissionPrintFastSpatialAndIntermediate(IGpuDevice& dev, FilmEngineRuntime& rt,
                                                     OpticalPrintPipeline& printPipe, const AssetPackView& pack)
{
    std::cout << "--- Test 2: TransmissionPrint (Vision 2383 Fast vs Oracle, Cholesky GH, Spatial & Multi-Gen) ---\n";
    auto v500  = pack.resolveFilmStock("vision500t");
    auto v2383 = pack.resolveTransmissionPrint("vision2383");
    EXPECT_TRUE(v500 && v2383, "resolve vision500t and vision2383");
    if (!v500 || !v2383) return;

    constexpr uint32_t W = 96, H = 16;
    auto scene = uploadColorCheckerScene(dev, W, H);
    auto dev500 = simulateCleanFilm(rt, dev, scene, "vision500t", W, H, true);

    auto outLinear = dev.createTexture({W, H, 1, PixelFormat::RGBA16Float, TextureDim::Tex2D,
                                        TextureUsage::RenderTarget | TextureUsage::CopySrc, "Print2383Out"});

    TransmissionPrintConfig cfg{};
    cfg.print_id               = "vision2383";
    cfg.use_additive_printer   = true;
    cfg.use_xenon_viewing_lamp = true;
    cfg.adapt_to_lad_white     = true;
    cfg.enable_cholesky_gh     = false;
    cfg.display.gamut          = DisplayGamut::Rec2020;
    cfg.display.transfer       = DisplayTransfer::Linear;

    auto fastRes = printPipe.renderTransmissionPrintFast(dev500, cfg, outLinear);
    EXPECT_TRUE(fastRes.ok, "renderTransmissionPrintFast succeeded");
    auto gpuPatches = readbackLinearRec2020Patches(dev, outLinear, W, H);

    // Solve matching additive printer lamp in FP64 oracle (using exact same path as resolveTransmissionPrinterLamp)
    std::array<float, 3> refOffF{};
    auto addLamp = resolveTransmissionPrinterLamp(*v500->material, *v2383, cfg, &refOffF);
    std::array<double, 3> oracleLadAnchor{};
    for (int c = 0; c < 3; ++c) {
        oracleLadAnchor[c] = static_cast<double>(refOffF[c]) - static_cast<double>(v2383->timing_offset_logh[c]);
    }

    double sumDe = 0.0, maxDe = 0.0;
    for (size_t i = 0; i < 24; ++i) {
        auto devO = simulateFilmPoint(kColorChecker2005Goldens[i].rec2020_d65, *v500, 0.0, true, 0.0);
        auto prO  = printFilmToTransmissionPrint(*v500->material, devO.net_d, *v2383, addLamp,
                                                 illuminantXenonProjectionNorm(), oracleLadAnchor, 0.0, true);
        Vec3d gpuXyz = toVec3d(rec2020ToXYZ({gpuPatches[i].x, gpuPatches[i].y, gpuPatches[i].z}));
        double de = ciede2000(xyzToLabD65(gpuXyz), xyzToLabD65(prO.xyz_d65));
        sumDe += de;
        maxDe = std::max(maxDe, de);
    }
    double meanDe = sumDe / 24.0;
    EXPECT_TRUE(meanDe < 0.15 && maxDe < 0.35, "GPU Fast Vision 2383 vs FP64 Oracle < 0.15 mean / < 0.35 max dE00");

    // 2B. Cholesky 6-pt 3D GH Preview Parity activation test (verify Jensen curvature shift on toe/shoulder!)
    DevelopedFilm devWithVar = dev500;
    devWithVar.missing_grain_var.active = true;
    devWithVar.missing_grain_var.luma_corr_share = 0.60f;
    for (int c = 0; c < 3; ++c) {
        for (int b = 0; b < 16; ++b) {
            devWithVar.missing_grain_var.var_by_density[c][b] = 0.08f * 0.08f; // 0.08 D missing grain sigma
        }
    }
    cfg.enable_cholesky_gh = true;
    auto ghRes = printPipe.renderTransmissionPrintFast(devWithVar, cfg, outLinear);
    EXPECT_TRUE(ghRes.ok, "Cholesky 6-pt GH Vision 2383 render succeeded");
    auto ghPatches = readbackLinearRec2020Patches(dev, outLinear, W, H);
    // On high-gamma Vision 2383, deep shadow (Black #24, idx 23) lies on convex exponential tail -> E[f(D+eps)] > f(D)!
    // Bright white (#19, idx 18) sits near print toe/rolloff -> E[f(D+eps)] shifts downward!
    EXPECT_TRUE(ghPatches[23].y > gpuPatches[23].y * 1.05, "Cholesky 6-pt GH lifts convex shadow tail (Jensen)");
    EXPECT_TRUE(ghPatches[18].y < gpuPatches[18].y * 0.995, "Cholesky 6-pt GH compresses concave highlight toe (Jensen)");

    // 2C. Full Spatial Release Print (zero MTF/grain must match Fast path tightly, non-zero grain adds texture!)
    TransmissionPrintConfig spCfg = cfg;
    spCfg.enable_cholesky_gh = false;
    spCfg.print_mtf_sigma_mm = 0.0f;
    spCfg.print_grain_sigma48 = 0.0f;
    auto spDev = printPipe.developTransmissionPrintSpatial(dev500, spCfg);
    EXPECT_TRUE(spDev.ok && spDev.developed.density_tex.valid(), "Spatial TransmissionPrint develop succeeded");
    auto spView = printPipe.renderDevelopedDirectView(spDev.developed, illuminantXenonProjectionNorm(),
                                                      true, false, 0.0f, cfg.grade, cfg.display, outLinear);
    EXPECT_TRUE(spView.ok, "Spatial TransmissionPrint DirectView succeeded");
    auto spPatches = readbackLinearRec2020Patches(dev, outLinear, W, H);
    double maxFastVsSpatialDe = 0.0;
    for (size_t i = 0; i < 24; ++i) {
        auto xyzA = toVec3d(rec2020ToXYZ({gpuPatches[i].x, gpuPatches[i].y, gpuPatches[i].z}));
        auto xyzB = toVec3d(rec2020ToXYZ({spPatches[i].x,  spPatches[i].y,  spPatches[i].z}));
        maxFastVsSpatialDe = std::max(maxFastVsSpatialDe, ciede2000(xyzToLabD65(xyzA), xyzToLabD65(xyzB)));
    }
    EXPECT_TRUE(maxFastVsSpatialDe < 0.25, "Spatial 2383 (0 MTF/grain) matches Fast 2383 < 0.25 dE00");

    // 2D. Multi-Generation Optical Intermediate Loop: 500T -> Gen1 DevelopedFilm -> Gen2 DevelopedFilm -> DirectView!
    spCfg.print_mtf_sigma_mm  = 0.004f;
    spCfg.print_grain_sigma48 = 0.004f;
    auto gen2 = printPipe.developTransmissionPrintSpatial(spDev.developed, spCfg);
    EXPECT_TRUE(gen2.ok && gen2.developed.density_tex.valid(), "Multi-Gen Optical Intermediate (Gen2) succeeded");
    auto gen2View = printPipe.renderDevelopedDirectView(gen2.developed, illuminantXenonProjectionNorm(),
                                                        true, false, 0.0f, cfg.grade, cfg.display, outLinear);
    EXPECT_TRUE(gen2View.ok, "Multi-Gen Optical Intermediate DirectView succeeded");

    dev.destroyTexture({spDev.developed.density_tex.id});
    dev.destroyTexture({gen2.developed.density_tex.id});
    dev.destroyTexture(outLinear);

    // 2E. Vision 2383 1/8 Preview vs 1:1 Export Cholesky GH Parity (< 1% mean drift & < 0.50 dE00!)
    {
        constexpr uint32_t FW = 512, FH = 256, PW = 64, PH = 32;
        auto mkPatchScene = [&](uint32_t sw, uint32_t sh) {
            std::vector<float> pix(sw * sh * 4, 1.0f);
            for (uint32_t y = 0; y < sh; ++y) {
                for (uint32_t x = 0; x < sw; ++x) {
                    size_t pidx = (y < sh / 2) ? 23 : 21; // Bottom: 18% mid-grey, Top: deep black (highest Jensen curvature)
                    const auto& c = kColorChecker2005Goldens[pidx].rec2020_d65;
                    size_t o = (static_cast<size_t>(y) * sw + x) * 4;
                    pix[o + 0] = static_cast<float>(c.x);
                    pix[o + 1] = static_cast<float>(c.y);
                    pix[o + 2] = static_cast<float>(c.z);
                }
            }
            auto t = dev.createTexture({sw, sh, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                        TextureUsage::Sampled | TextureUsage::CopyDst, "GH2383In"});
            dev.uploadTexture2D(t, {reinterpret_cast<const uint8_t*>(pix.data()), pix.size() * 4}, sw * 16);
            return t;
        };
        auto fullIn = mkPatchScene(FW, FH);
        auto prevIn = mkPatchScene(PW, PH);

        RenderRequest reqFull{};
        reqFull.scene_tex = fullIn;
        reqFull.scene_content_hash = 0x23830001ull;
        reqFull.simulate.stock_id = "vision500t";
        reqFull.simulate.enable_mtf = false; reqFull.simulate.enable_halation = false; reqFull.simulate.enable_grain = true;
        reqFull.simulate.frame_seed = 4242u;
        reqFull.simulate.gate_width_mm = 0.006f * FW; reqFull.simulate.gate_height_mm = 0.006f * FH; // Exact 6 um export pitch!
        reqFull.simulate.export_width_px = FW;

        RenderRequest reqPrev = reqFull;
        reqPrev.scene_tex = prevIn;
        reqPrev.scene_content_hash = 0x23830002ull;
        reqPrev.simulate.export_width_px = FW; // 1/8 preview of 512px export -> populates exact missing_grain_var!

        auto rrFull = rt.developToOwnedFilm(reqFull);
        auto rrPrev = rt.developToOwnedFilm(reqPrev);
        EXPECT_TRUE(rrFull.ok, "2383 1:1 export develop");
        EXPECT_TRUE(rrPrev.ok, "2383 1/8 preview develop");
        const auto& devFull = rrFull.developed;
        const auto& devPrev = rrPrev.developed;
        EXPECT_TRUE(devPrev.missing_grain_var.active && !devFull.missing_grain_var.active,
                    "2383 1/8 preview activates missing_grain_var while 1:1 export does not");

        auto outFull = dev.createTexture({FW, FH, 1, PixelFormat::RGBA16Float, TextureDim::Tex2D,
                                          TextureUsage::RenderTarget | TextureUsage::CopySrc, "GH2383FullOut"});
        auto outPrev = dev.createTexture({PW, PH, 1, PixelFormat::RGBA16Float, TextureDim::Tex2D,
                                          TextureUsage::RenderTarget | TextureUsage::CopySrc, "GH2383PrevOut"});
        TransmissionPrintConfig ghCfg = cfg;
        ghCfg.enable_cholesky_gh = true;
        EXPECT_TRUE(printPipe.renderTransmissionPrintFast(devFull, ghCfg, outFull).ok, "2383 1:1 export render");
        EXPECT_TRUE(printPipe.renderTransmissionPrintFast(devPrev, ghCfg, outPrev).ok, "2383 1/8 preview GH render");

        auto avgHalf = [&](GpuTextureHandle h, uint32_t w, uint32_t ht, bool topHalf) {
            std::vector<uint8_t> raw(static_cast<size_t>(w) * ht * 8);
            dev.readbackTexture2D(h, raw, w * 8);
            const auto* u16 = reinterpret_cast<const uint16_t*>(raw.data());
            uint32_t y0 = topHalf ? 2 : (ht / 2 + 2);
            uint32_t y1 = topHalf ? (ht / 2 - 2) : (ht - 2);
            Vec3d acc{}; double cnt = 0.0;
            for (uint32_t y = y0; y < y1; ++y) {
                for (uint32_t x = 2; x < w - 2; ++x) {
                    size_t o = (static_cast<size_t>(y) * w + x) * 4;
                    acc.x += halfToFloat(u16[o + 0]); acc.y += halfToFloat(u16[o + 1]); acc.z += halfToFloat(u16[o + 2]);
                    cnt += 1.0;
                }
            }
            return Vec3d{acc.x / cnt, acc.y / cnt, acc.z / cnt};
        };
        for (bool topHalf : {true, false}) {
            auto fAvg = avgHalf(outFull, FW, FH, topHalf);
            auto pAvg = avgHalf(outPrev, PW, PH, topHalf);
            double relDrift = std::abs(pAvg.y - fAvg.y) / std::max(fAvg.y, 1e-4);
            double de = ciede2000(xyzToLabD65(toVec3d(rec2020ToXYZ({fAvg.x, fAvg.y, fAvg.z}))),
                                  xyzToLabD65(toVec3d(rec2020ToXYZ({pAvg.x, pAvg.y, pAvg.z}))));
            EXPECT_TRUE(relDrift < 0.05 && de < 0.50, "Vision 2383 1/8 preview GH matches 1:1 export (< 5% shadow drift, < 0.50 dE00)");
        }
        dev.destroyTexture(fullIn); dev.destroyTexture(prevIn);
        dev.destroyTexture(outFull); dev.destroyTexture(outPrev);
        dev.destroyTexture({devFull.density_tex.id}); dev.destroyTexture({devPrev.density_tex.id});
    }

    dev.destroyTexture(scene);
    std::printf("  [PASS] 2383 Fast GPU vs Oracle: mean=%.4f dE00, max=%.4f dE00 | Fast-vs-Spatial max=%.4f dE00 | Cholesky GH shadow %.4f->%.4f, white %.4f->%.4f | Multi-Gen OK\n",
                meanDe, maxDe, maxFastVsSpatialDe, gpuPatches[23].y, ghPatches[23].y, gpuPatches[18].y, ghPatches[18].y);
}

void testReflectionPaperRA4AndSplitGradeVC(IGpuDevice& dev, FilmEngineRuntime& rt,
                                           OpticalPrintPipeline& printPipe, const AssetPackView& pack)
{
    std::cout << "--- Test 3: ReflectionPaper (RA-4 Color GPU vs Oracle + 2-Pass Split-Grade VC B&W & Callier) ---\n";
    auto v500 = pack.resolveFilmStock("vision500t");
    auto hp5  = pack.resolveFilmStock("hp5plus400");
    auto ra4  = pack.resolveReflectionPaper("ra4_color_paper");
    auto vcBw = pack.resolveReflectionPaper("vc_bw_multigrade");
    EXPECT_TRUE(v500 && hp5 && ra4 && vcBw, "resolve stocks and papers");
    if (!v500 || !hp5 || !ra4 || !vcBw) return;

    constexpr uint32_t W = 96, H = 16;
    auto scene = uploadColorCheckerScene(dev, W, H);
    auto dev500 = simulateCleanFilm(rt, dev, scene, "vision500t", W, H, true);
    auto outLinear = dev.createTexture({W, H, 1, PixelFormat::RGBA16Float, TextureDim::Tex2D,
                                        TextureUsage::RenderTarget | TextureUsage::CopySrc, "PaperOut"});

    // 3A. Color RA-4 Paper GPU vs FP64 Oracle
    ReflectionPaperColorConfig raCfg{};
    raCfg.paper_id           = "ra4_color_paper";
    raCfg.enlarger_kelvin    = 3200.0f;
    raCfg.viewing_kelvin     = 6504.0f;
    raCfg.enable_cholesky_gh = false;
    raCfg.display.gamut      = DisplayGamut::Rec2020;
    raCfg.display.transfer   = DisplayTransfer::Linear;

    auto raRes = printPipe.renderReflectionPaperColorFast(dev500, raCfg, outLinear);
    EXPECT_TRUE(raRes.ok, "renderReflectionPaperColorFast succeeded");
    auto gpuRa4 = readbackLinearRec2020Patches(dev, outLinear, W, H);

    const auto lamp3200 = planckianIlluminantNorm(3200.0f);
    // Sync oracle with RA-4 neutral default timing anchor (same 18% grey achromatic calibration as OpticalPrintPipeline)
    const auto& xBar = cieXBar(); const auto& yBar = cieYBar(); const auto& zBar = cieZBar();
    const auto& viewD65 = illuminantD65Norm();
    std::array<double, 81> paperBaseD{};
    for (size_t w = 0; w < kSpectralBands; ++w)
        paperBaseD[w] = -std::log10(std::max(static_cast<double>(ra4->substrate_reflectance[w]), 1e-6));
    auto evalRa4XYZ = [&](const std::array<double, 3>& d) {
        double X = 0, Y = 0, Z = 0, Yw = 0;
        for (size_t w = 0; w < kSpectralBands; ++w) {
            double D = paperBaseD[w] + d[0]*ra4->unit_dyes[0][w] + d[1]*ra4->unit_dyes[1][w] + d[2]*ra4->unit_dyes[2][w];
            double R = std::exp(-D * std::log(10.0));
            X += viewD65[w]*R*xBar[w]; Y += viewD65[w]*R*yBar[w]; Z += viewD65[w]*R*zBar[w]; Yw += viewD65[w]*yBar[w];
        }
        return std::array<double, 3>{X/Yw, Y/Yw, Z/Yw};
    };
    double Xn=0, Yn=0, Zn=0;
    for (size_t w=0; w<kSpectralBands; ++w) { Xn += viewD65[w]*xBar[w]; Yn += viewD65[w]*yBar[w]; Zn += viewD65[w]*zBar[w]; }
    std::array<double, 3> targetXYZ = {0.18*Xn/Yn, 0.18, 0.18*Zn/Yn};
    std::array<double, 3> dPaper = {0.65, 0.65, 0.65};
    for (int it=0; it<20; ++it) {
        auto f = evalRa4XYZ(dPaper);
        std::array<double, 3> r = {std::log(f[0]/targetXYZ[0]), std::log(f[1]/targetXYZ[1]), std::log(f[2]/targetXYZ[2])};
        double J[3][3]={};
        for (int k=0; k<3; ++k) { auto dp=dPaper; dp[k]+=1e-4; auto fp=evalRa4XYZ(dp); for (int c=0;c<3;++c) J[c][k]=(std::log(fp[c]/f[c]))/1e-4; }
        double det = J[0][0]*(J[1][1]*J[2][2]-J[1][2]*J[2][1])-J[0][1]*(J[1][0]*J[2][2]-J[1][2]*J[2][0])+J[0][2]*(J[1][0]*J[2][1]-J[1][1]*J[2][0]);
        if (std::abs(det)<1e-12) break;
        double inv[3][3]={{(J[1][1]*J[2][2]-J[1][2]*J[2][1])/det,-(J[0][1]*J[2][2]-J[0][2]*J[2][1])/det,(J[0][1]*J[1][2]-J[0][2]*J[1][1])/det},
                          {-(J[1][0]*J[2][2]-J[1][2]*J[2][0])/det,(J[0][0]*J[2][2]-J[0][2]*J[2][0])/det,-(J[0][0]*J[1][2]-J[0][2]*J[1][0])/det},
                          {(J[1][0]*J[2][1]-J[1][1]*J[2][0])/det,-(J[0][0]*J[2][1]-J[0][1]*J[2][0])/det,(J[0][0]*J[1][1]-J[0][1]*J[1][0])/det}};
        for (int k=0;k<3;++k) dPaper[k]=std::clamp(dPaper[k]-(inv[k][0]*r[0]+inv[k][1]*r[1]+inv[k][2]*r[2]), 0.05, 2.5);
    }
    std::array<double, 3> ra4Shift{};
    for (int c=0; c<3; ++c) {
        const auto& cv = ra4->components[0].curves[c];
        double lo=cv.log_h.front(), hi=cv.log_h.back();
        for (int it=0; it<48; ++it) { double m=0.5*(lo+hi); if (cv.evaluate(float(m))<dPaper[c]) lo=m; else hi=m; }
        double e=0;
        for (size_t w=0; w<kSpectralBands; ++w) {
            double D = v500->material->base_mask_spectrum[w] + v500->material->nominal_midgrey_d[0]*v500->material->unit_dyes[0][w]
                     + v500->material->nominal_midgrey_d[1]*v500->material->unit_dyes[1][w] + v500->material->nominal_midgrey_d[2]*v500->material->unit_dyes[2][w];
            e += lamp3200[w]*std::exp(-D*std::log(10.0))*ra4->components[0].spectral_sensitivities[c][w];
        }
        ra4Shift[c] = 0.5*(lo+hi) - std::log10(std::max(e, 1e-12));
    }
    EnlargerExposurePass raPass{lamp3200, flatUnitSpectrum(), 0.0, 0.0, ra4Shift};
    double sumDeRa4 = 0.0, maxDeRa4 = 0.0;
    for (size_t i = 0; i < 24; ++i) {
        auto devO = simulateFilmPoint(kColorChecker2005Goldens[i].rec2020_d65, *v500, 0.0, true, 0.0);
        auto prO  = printFilmToReflectionPaperSplitGrade(*v500->material, devO.net_d, *ra4, {&raPass, 1}, illuminantD65Norm());
        auto gpuXyz = toVec3d(rec2020ToXYZ({gpuRa4[i].x, gpuRa4[i].y, gpuRa4[i].z}));
        double de = ciede2000(xyzToLabD65(gpuXyz), xyzToLabD65(prO.xyz_d65));
        sumDeRa4 += de;
        maxDeRa4 = std::max(maxDeRa4, de);
    }
    double meanDeRa4 = sumDeRa4 / 24.0;
    EXPECT_TRUE(meanDeRa4 < 0.25 && maxDeRa4 < 0.80, "GPU RA-4 Paper vs FP64 Oracle < 0.25 mean / < 0.80 max dE00");
    // Verify exact achromatic 18% grey [0.18, 0.18, 0.18] renders strictly neutral (|a*|, |b*| < 0.35) on RA-4 default!
    {
        std::vector<float> g18(16 * 16 * 4, 1.0f);
        for (size_t i = 0; i < 16 * 16; ++i) { g18[i * 4 + 0] = 0.18f; g18[i * 4 + 1] = 0.18f; g18[i * 4 + 2] = 0.18f; }
        auto g18In  = dev.createTexture({16, 16, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                         TextureUsage::Sampled | TextureUsage::CopyDst, "Ra4Grey18In"});
        auto g18Out = dev.createTexture({16, 16, 1, PixelFormat::RGBA16Float, TextureDim::Tex2D,
                                         TextureUsage::RenderTarget | TextureUsage::CopySrc, "Ra4Grey18Out"});
        dev.uploadTexture2D(g18In, {reinterpret_cast<const uint8_t*>(g18.data()), g18.size() * 4}, 16 * 16);
        auto dev18 = simulateCleanFilm(rt, dev, g18In, "vision500t", 16, 16, true);
        EXPECT_TRUE(printPipe.renderReflectionPaperColorFast(dev18, raCfg, g18Out).ok, "RA-4 18% grey render");
        std::vector<uint16_t> r18(16 * 16 * 4);
        dev.readbackTexture2D(g18Out, {reinterpret_cast<uint8_t*>(r18.data()), r18.size() * 2}, 16 * 8);
        size_t mid = (8u * 16u + 8u) * 4u;
        auto ra4MidLab = xyzToLabD65(toVec3d(rec2020ToXYZ({halfToFloat(r18[mid]), halfToFloat(r18[mid + 1]), halfToFloat(r18[mid + 2])})));
        EXPECT_TRUE(std::abs(ra4MidLab.a) < 0.35 && std::abs(ra4MidLab.b) < 0.35 && ra4MidLab.L > 47.0 && ra4MidLab.L < 53.0,
                    "RA-4 default renders exact 18% grey neutral (|a*|,|b*| < 0.35, L* ~ 50)");
        dev.destroyTexture(g18In);
        dev.destroyTexture(g18Out);
    }

    // 3A-i-b. v6 Physics regressions: QDI-Hill dir_release_gamma on Portra 400 + per-layer dye amounts on Ektacolor Edge
    if (auto p400 = pack.resolveFilmStock("portra400"); p400.has_value()) {
        EXPECT_TRUE(std::abs(p400->dir_release_gamma[0] - 2.0f) < 1e-3f &&
                    std::abs(p400->dir_release_gamma[1] - 2.0f) < 1e-3f &&
                    std::abs(p400->dir_release_gamma[2] - 2.0f) < 1e-3f,
                    "v6: portra400 loads Hill DIR dir_release_gamma == [2.0, 2.0, 2.0]");
        if (auto edge = pack.resolveReflectionPaper("ektacolor-edge"); edge.has_value()) {
            EXPECT_TRUE(edge->curves_exclude_base, "ektacolor-edge curves are dye amounts above its own base");
            auto devP400 = simulateCleanFilm(rt, dev, scene, "portra400", W, H, true);
            ReflectionPaperColorConfig edgeCfg = raCfg;
            edgeCfg.paper_id = "ektacolor-edge";
            EXPECT_TRUE(printPipe.renderReflectionPaperColorFast(devP400, edgeCfg, outLinear).ok,
                        "v6: Portra 400 -> Ektacolor Edge render succeeded");
            auto edgePatches = readbackLinearRec2020Patches(dev, outLinear, W, H);
            auto greenLab = xyzToLabD65(toVec3d(rec2020ToXYZ({edgePatches[13].x, edgePatches[13].y, edgePatches[13].z})));
            auto midLab   = xyzToLabD65(toVec3d(rec2020ToXYZ({edgePatches[21].x, edgePatches[21].y, edgePatches[21].z})));
            double greenC = std::hypot(greenLab.a, greenLab.b);
            std::cout << "  Ektacolor Edge green chroma " << greenC << "\n";
            EXPECT_TRUE(greenC > 32.0, "v6: 3D Status-A Ektacolor Edge preserves full green chroma (C* > 32, not collapsed 1D)");
            EXPECT_TRUE(std::abs(midLab.a) < 2.0 && std::abs(midLab.b) < 2.0,
                        "v6: Ektacolor Edge holds Neutral 5 achromatic (|a*|,|b*| < 2.0)");
        }
    }

    // 3A-ii. 4-entry LRU cache pinned 4-pass split-grade VC test (pinned LUTs NEVER evicted mid-dispatch!)
    {
        auto devHp5Small = simulateCleanFilm(rt, dev, scene, "hp5plus400", W, H, false);
        SpectralLUTCache tinyLut(dev, 4);
        EXPECT_TRUE(tinyLut.initPipelines(false), "tiny 4-entry LRU cache init");
        OpticalPrintPipeline tinyPrint(dev, pack, tinyLut, rt.transientPool());
        EXPECT_TRUE(tinyPrint.initPipelines(false), "tiny print pipeline init");
        Spectrum81 f0{}, f1{}, f2{}, f3{};
        f0.fill(1.0f); f1.fill(0.8f); f2.fill(0.6f); f3.fill(0.4f);
        std::array<VcEnlargerPassConfig, 4> fourPasses = {{
            {3000.0f, f0, -2.0f, 0.0f, 0.0f},
            {3200.0f, f1, -2.0f, 0.0f, 0.0f},
            {3400.0f, f2, -2.0f, 0.0f, 0.0f},
            {3600.0f, f3, -2.0f, 0.0f, 0.0f}
        }};
        ReflectionPaperVcConfig vcTiny{};
        vcTiny.display.gamut = DisplayGamut::Rec2020; vcTiny.display.transfer = DisplayTransfer::Linear;
        auto outTiny = dev.createTexture({W, H, 1, PixelFormat::RGBA16Float, TextureDim::Tex2D,
                                          TextureUsage::RenderTarget | TextureUsage::CopySrc, "VcTinyOut"});
        EXPECT_TRUE(tinyPrint.renderReflectionPaperSplitGradeVC(devHp5Small, vcTiny, fourPasses, outTiny).ok,
                    "4-pass split-grade VC under 4-entry LRU succeeds with pinned LUTs");
        EXPECT_TRUE(printPipe.renderReflectionPaperSplitGradeVC(devHp5Small, vcTiny, fourPasses, outLinear).ok,
                    "4-pass split-grade VC under 64-entry LRU succeeds");
        auto pTiny = readbackLinearRec2020Patches(dev, outTiny, W, H);
        auto pFull = readbackLinearRec2020Patches(dev, outLinear, W, H);
        EXPECT_NEAR(pTiny[21].y, pFull[21].y, 1e-3, "4-entry pinned LRU matches 64-entry LRU identically");
        dev.destroyTexture(outTiny);
    }

    // 3B. Multi-Pass Split-Grade VC B&W Fiber Paper on HP5+ R32Float
    auto devHp5 = simulateCleanFilm(rt, dev, scene, "hp5plus400", W, H, false);
    Spectrum81 yellowFilter{}, magentaFilter{};
    for (size_t w = 0; w < kSpectralBands; ++w) {
        float wl = kSpectralMinNm + kSpectralStepNm * static_cast<float>(w);
        yellowFilter[w]  = (wl >= 490.0f) ? 0.98f : 0.01f;
        magentaFilter[w] = (wl <= 470.0f || wl >= 600.0f) ? 0.98f : 0.01f;
    }

    ReflectionPaperVcConfig vcCfg{};
    vcCfg.paper_id         = "vc_bw_multigrade";
    vcCfg.viewing_kelvin   = 6504.0f;
    vcCfg.display.gamut    = DisplayGamut::Rec2020;
    vcCfg.display.transfer = DisplayTransfer::Linear;

    auto readPaperPatchD = [&](GpuTextureHandle paperU16Tex, int patchIdx) {
        std::vector<uint16_t> raw(static_cast<size_t>(W) * H * 4);
        dev.readbackTexture2D(paperU16Tex, std::span<uint8_t>(reinterpret_cast<uint8_t*>(raw.data()), raw.size() * sizeof(uint16_t)), W * 8);
        uint32_t x = (static_cast<uint32_t>(patchIdx) * W) / 24 + (W / 48);
        size_t off = (static_cast<size_t>(H / 2) * W + x) * 4;
        return DensityEncoding{}.unpackUint16(raw[off]);
    };

    VcEnlargerPassConfig softPass{3200.0f, yellowFilter, 0.0f, 0.0f, 0.0f};
    VcEnlargerPassConfig hardPass{3200.0f, magentaFilter, 0.0f, 0.0f, 0.0f};
    std::array<VcEnlargerPassConfig, 2> splitPasses = {{
        {3200.0f, yellowFilter,  -1.0f, 0.0f, 0.0f},
        {3200.0f, magentaFilter, -1.0f, 0.0f, 0.0f}
    }};
    std::array<VcEnlargerPassConfig, 2> twoHalves = {{
        {3200.0f, yellowFilter, -1.0f, 0.0f, 0.0f},
        {3200.0f, yellowFilter, -1.0f, 0.0f, 0.0f}
    }};
    auto hp5Mid = simulateFilmPoint(kColorChecker2005Goldens[21].rec2020_d65, *hp5);
    float condStops = static_cast<float>((hp5->material->callier_q[0] - 1.0) * hp5Mid.net_d[0] / std::log10(2.0));
    VcEnlargerPassConfig condPass{3200.0f, yellowFilter, condStops, 1.0f, 0.0f};

    GpuTextureHandle dSoftTex{}, dHardTex{}, dSplitTex{}, dTwoHTex{}, dCondTex{};
    EXPECT_TRUE(printPipe.renderReflectionPaperSplitGradeVC(devHp5, vcCfg, {&softPass, 1}, outLinear, &dSoftTex).ok, "VC soft");
    EXPECT_TRUE(printPipe.renderReflectionPaperSplitGradeVC(devHp5, vcCfg, {&hardPass, 1}, outLinear, &dHardTex).ok, "VC hard");
    EXPECT_TRUE(printPipe.renderReflectionPaperSplitGradeVC(devHp5, vcCfg, splitPasses,    outLinear, &dSplitTex).ok, "VC split");
    EXPECT_TRUE(printPipe.renderReflectionPaperSplitGradeVC(devHp5, vcCfg, twoHalves,      outLinear, &dTwoHTex).ok, "VC two halves");
    EXPECT_TRUE(printPipe.renderReflectionPaperSplitGradeVC(devHp5, vcCfg, {&condPass, 1}, outLinear, &dCondTex).ok, "VC condenser");

    float cSoft  = readPaperPatchD(dSoftTex,  22) - readPaperPatchD(dSoftTex,  19);
    float cSplit = readPaperPatchD(dSplitTex, 22) - readPaperPatchD(dSplitTex, 19);
    float cHard  = readPaperPatchD(dHardTex,  22) - readPaperPatchD(dHardTex,  19);
    float cCond  = readPaperPatchD(dCondTex,  22) - readPaperPatchD(dCondTex,  19);
    float halfSumDiff = std::abs(readPaperPatchD(dSoftTex, 21) - readPaperPatchD(dTwoHTex, 21));

    EXPECT_TRUE(cSoft > 0.10f && cSplit > cSoft && cSplit < cHard && cHard > cSoft * 1.5f,
                "GPU VC split-grade contrast ordering: soft < split < hard");
    EXPECT_TRUE(halfSumDiff < 0.001f, "GPU linear exposure sum invariance: 0.5*t + 0.5*t == 1.0*t (< 0.001 D)");
    EXPECT_TRUE(cCond > cSoft * 1.25f, "GPU Callier condenser boosts B&W contrast > 1.25x");

    // Verify GPU split-grade paper density against FP64 FilmTestOracle
    std::array<EnlargerExposurePass, 2> oracleSplit = {{
        {lamp3200, yellowFilter,  -1.0, 0.0},
        {lamp3200, magentaFilter, -1.0, 0.0}
    }};
    double maxVcOracleErr = 0.0;
    for (int idx : {18, 19, 20, 21, 22, 23}) {
        auto hp5O = simulateFilmPoint(kColorChecker2005Goldens[idx].rec2020_d65, *hp5);
        auto vcO  = printFilmToReflectionPaperSplitGrade(*hp5->material, hp5O.net_d, *vcBw, oracleSplit, illuminantD65Norm());
        maxVcOracleErr = std::max(maxVcOracleErr, std::abs(static_cast<double>(readPaperPatchD(dSplitTex, idx)) - vcO.paper_net_d[0]));
    }
    EXPECT_TRUE(maxVcOracleErr < 0.015, "GPU Split-Grade VC paper density matches FP64 Oracle < 0.015 D");

    dev.destroyTexture(dSoftTex);
    dev.destroyTexture(dHardTex);
    dev.destroyTexture(dSplitTex);
    dev.destroyTexture(dTwoHTex);
    dev.destroyTexture(dCondTex);
    dev.destroyTexture(outLinear);
    dev.destroyTexture(scene);
    std::printf("  [PASS] RA-4 GPU vs Oracle: mean=%.4f dE00, max=%.4f dE00 | VC B&W DeltaD soft=%.3f/split=%.3f/hard=%.3f/cond=%.3f | halfSumErr=%.5f D | vcOracleErr=%.5f D\n",
                meanDeRa4, maxDeRa4, cSoft, cSplit, cHard, cCond, halfSumDiff, maxVcOracleErr);
}

void testFilmScannerAllTiersAndProducerAgnosticPrint(IGpuDevice& dev, FilmEngineRuntime& rt,
                                                     OpticalPrintPipeline& printPipe, const AssetPackView& pack)
{
    std::cout << "--- Test 4: FilmScanner (Tiers 1/2/3, 6 LampxSensor Setups, Dense Noise, Scan->2383 & Scan->VC) ---\n";
    auto v500 = pack.resolveFilmStock("vision500t");
    auto hp5  = pack.resolveFilmStock("hp5plus400");
    EXPECT_TRUE(v500 && hp5, "resolve vision500t and hp5plus400");
    if (!v500 || !hp5) return;

    FilmScanner scanner(dev, pack);
    EXPECT_TRUE(scanner.initPipelines(false), "FilmScanner GPU pipelines compiled");

    // Precompute ground-truth ColorChecker 2005 analytical net densities on Vision3 500T
    std::array<std::array<double, 4>, 24> trueD500{};
    for (size_t i = 0; i < 24; ++i) {
        trueD500[i] = simulateFilmPoint(kColorChecker2005Goldens[i].rec2020_d65, *v500, 0.0, true, 0.0).net_d;
    }

    constexpr uint32_t W = 96, H = 16;
    const ScannerBacklightKind lamps[3] = {
        ScannerBacklightKind::WhiteLED, ScannerBacklightKind::RGB_LED, ScannerBacklightKind::Halogen3200K
    };
    const ScannerSensorKind sensors[2] = {
        ScannerSensorKind::GenericBayerCMOS, ScannerSensorKind::NarrowbandFilmScanner
    };

    double worstNeutralErr = 0.0, worstColorErr = 0.0;
    for (auto lk : lamps) {
        auto lampSpec = scannerBacklightSpectrum(lk);
        for (auto sk : sensors) {
            auto sensSpec = scannerSensorSensitivities(sk);

            // Synthesize 24-patch physical scan via VirtualForwardScanner (exact 81-band FP64)
            std::vector<float> scanPix(static_cast<size_t>(W) * H * 4, 1.0f);
            std::array<float, 3> rebateRgb{1.0f, 1.0f, 1.0f};
            std::array<float, 3> backlightRgb{1.0f, 1.0f, 1.0f};
            for (size_t i = 0; i < 24; ++i) {
                auto vs = virtualScanFilmPoint(*v500->material, trueD500[i], lampSpec, sensSpec, 0.0, {0.002, 0.002, 0.002});
                if (i == 0) { rebateRgb = vs.clear_rebate_rgb; backlightRgb = vs.clear_backlight_rgb; }
                uint32_t x0 = (static_cast<uint32_t>(i) * W) / 24;
                uint32_t x1 = (static_cast<uint32_t>(i + 1) * W) / 24;
                for (uint32_t y = 0; y < H; ++y) {
                    for (uint32_t x = x0; x < x1; ++x) {
                        size_t off = (static_cast<size_t>(y) * W + x) * 4;
                        scanPix[off + 0] = vs.linear_rgb[0];
                        scanPix[off + 1] = vs.linear_rgb[1];
                        scanPix[off + 2] = vs.linear_rgb[2];
                        scanPix[off + 3] = 1.0f;
                    }
                }
            }
            auto scanTex = dev.createTexture({W, H, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                              TextureUsage::Sampled | TextureUsage::CopyDst, "VirtScanColor"});
            dev.uploadTexture2D(scanTex, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(scanPix.data()),
                                                                  scanPix.size() * sizeof(float)), W * 16);

            // Test BOTH FilmBorderRebate (Tier 2) and ClearBacklight (Tier 1)
            for (int modeIdx = 0; modeIdx < 2; ++modeIdx) {
                ScannerConfig cfg{};
                cfg.tier            = (modeIdx == 0) ? ScannerCalibrationTier::Tier2_GuidedSetup
                                                     : ScannerCalibrationTier::Tier1_PhysicallyCalibrated;
                cfg.target_stock_id = "vision500t";
                cfg.backlight_kind  = lk;
                cfg.sensor_kind     = sk;
                cfg.anchor_mode     = (modeIdx == 0) ? BaseAnchorMode::FilmBorderRebate : BaseAnchorMode::ClearBacklight;
                cfg.clear_base_rgb  = (modeIdx == 0) ? rebateRgb : backlightRgb;
                cfg.stray_light_rgb = {0.002f, 0.002f, 0.002f};
                cfg.color_separation = 1.0f;

                auto sr = scanner.scanToDevelopedFilm(scanTex, cfg);
                EXPECT_TRUE(sr.ok && sr.developed.density_tex.valid(), "FilmScanner color unmix succeeded");
                EXPECT_TRUE(sr.developed.exposure_ref == ExposureReference::UnknownUncalibrated,
                            "FilmScanner tags DevelopedFilm UnknownUncalibrated");

                std::vector<uint16_t> outU16(static_cast<size_t>(W) * H * 4);
                dev.readbackTexture2D({sr.developed.density_tex.id},
                                      std::span<uint8_t>(reinterpret_cast<uint8_t*>(outU16.data()), outU16.size() * sizeof(uint16_t)),
                                      W * 8);
                for (size_t i = 0; i < 24; ++i) {
                    uint32_t x = (static_cast<uint32_t>(i) * W) / 24 + (W / 48);
                    size_t off = (static_cast<size_t>(H / 2) * W + x) * 4;
                    for (int c = 0; c < 3; ++c) {
                        double rec = sr.developed.encoding.unpackUint16(outU16[off + c]);
                        double err = std::abs(rec - trueD500[i][c]);
                        worstColorErr = std::max(worstColorErr, err);
                        if (i >= 18) worstNeutralErr = std::max(worstNeutralErr, err);
                    }
                }
                dev.destroyTexture({sr.developed.density_tex.id});
            }
            dev.destroyTexture(scanTex);
        }
    }
    EXPECT_TRUE(worstNeutralErr < 0.025, "FilmScanner Tier1/2 neutral recovery < 0.025 D across all 6 setups");
    EXPECT_TRUE(worstColorErr   < 0.035, "FilmScanner Tier1/2 ColorChecker recovery < 0.035 D across all 6 setups");

    // 4B. PictureAreaDetect & StrayLightEstimate on synthetic bordered frame
    constexpr uint32_t PW = 64, PH = 48;
    std::vector<float> bordered(PW * PH * 4, 0.98f); // Bright rebate border
    for (uint32_t y = 6; y < PH - 6; ++y) {
        for (uint32_t x = 8; x < PW - 8; ++x) {
            size_t off = (y * PW + x) * 4;
            bordered[off + 0] = 0.25f; bordered[off + 1] = 0.22f; bordered[off + 2] = 0.18f;
        }
    }
    // Dark holder edge in top-left corner carrying 0.004 stray flare
    for (uint32_t y = 0; y < 3; ++y)
        for (uint32_t x = 0; x < 3; ++x) {
            size_t off = (y * PW + x) * 4;
            bordered[off + 0] = 0.004f; bordered[off + 1] = 0.004f; bordered[off + 2] = 0.004f;
        }
    auto pa = detectPictureArea(bordered, PW, PH, 0.90f);
    EXPECT_TRUE(pa.x0 >= 6 && pa.x0 <= 10 && pa.y0 >= 4 && pa.y0 <= 8 && pa.x1 <= PW - 6, "detectPictureArea locates inner frame");
    auto stray = estimateStrayLightFromDarkMask(bordered, PW, PH, pa);
    EXPECT_TRUE(stray[0] >= 0.003f && stray[0] <= 0.006f, "estimateStrayLightFromDarkMask recovers dark-border flare");

    // 4C. Dense (D > 2.0) shot-noise stress bound via color_separation regularization!
    constexpr uint32_t NW = 64, NH = 64;
    auto lampLed = scannerBacklightSpectrum(ScannerBacklightKind::WhiteLED);
    auto sensBayer = scannerSensorSensitivities(ScannerSensorKind::GenericBayerCMOS);
    auto denseBase = virtualScanFilmPoint(*v500->material, {2.30, 2.35, 2.40, 0.0}, lampLed, sensBayer, 0.0, {0, 0, 0});
    std::mt19937 rng(12345);
    std::normal_distribution<float> noise(0.0f, 1.0f);
    std::vector<float> noisyDense(NW * NH * 4, 1.0f);
    for (size_t p = 0; p < NW * NH; ++p) {
        for (int c = 0; c < 3; ++c) {
            float sig = std::sqrt(std::max(denseBase.linear_rgb[c], 1e-6f)) * 0.002f; // Realistic CMOS shot noise
            noisyDense[p * 4 + c] = std::max(denseBase.linear_rgb[c] + sig * noise(rng), 1e-6f);
        }
    }
    auto noisyTex = dev.createTexture({NW, NH, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                       TextureUsage::Sampled | TextureUsage::CopyDst, "DenseNoisyScan"});
    dev.uploadTexture2D(noisyTex, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(noisyDense.data()),
                                                           noisyDense.size() * sizeof(float)), NW * 16);
    auto measureStd = [&](float colorSep) {
        ScannerConfig sc{};
        sc.tier = ScannerCalibrationTier::Tier2_GuidedSetup;
        sc.target_stock_id = "vision500t";
        sc.backlight_kind = ScannerBacklightKind::WhiteLED;
        sc.sensor_kind = ScannerSensorKind::GenericBayerCMOS;
        sc.clear_base_rgb = denseBase.clear_rebate_rgb;
        sc.color_separation = colorSep;
        auto sr = scanner.scanToDevelopedFilm(noisyTex, sc);
        EXPECT_TRUE(sr.ok, "dense noise scan succeeded");
        std::vector<uint16_t> raw(NW * NH * 4);
        dev.readbackTexture2D({sr.developed.density_tex.id},
                              std::span<uint8_t>(reinterpret_cast<uint8_t*>(raw.data()), raw.size() * sizeof(uint16_t)), NW * 8);
        dev.destroyTexture({sr.developed.density_tex.id});
        double sum = 0.0, sum2 = 0.0;
        for (size_t p = 0; p < NW * NH; ++p) {
            double v = sr.developed.encoding.unpackUint16(raw[p * 4 + 1]);
            sum += v; sum2 += v * v;
        }
        double mean = sum / (NW * NH);
        return std::sqrt(std::max(sum2 / (NW * NH) - mean * mean, 0.0));
    };
    double stdFull = measureStd(1.0f);
    double stdReg  = measureStd(0.65f);
    EXPECT_TRUE(stdReg < stdFull, "color_separation regularization strictly reduces shot-noise amplification in dense D>2.0 highlights");
    dev.destroyTexture(noisyTex);

    // 4C-ii. Verify density-adaptive color_separation=0.65 preserves clean midtone chart accuracy AND masked-rebate detectPictureArea!
    {
        std::vector<float> rebFrame(64 * 64 * 4, 1.0f);
        for (uint32_t y = 0; y < 64; ++y)
            for (uint32_t x = 0; x < 64; ++x) {
                bool inPic = (x >= 8 && x < 56 && y >= 10 && y < 54);
                size_t o = (static_cast<size_t>(y) * 64 + x) * 4;
                rebFrame[o + 0] = inPic ? 0.20f : 0.72f; // Orange C-41 rebate border around exposed picture!
                rebFrame[o + 1] = inPic ? 0.11f : 0.34f;
                rebFrame[o + 2] = inPic ? 0.06f : 0.14f;
            }
        auto picRect = detectPictureArea(rebFrame, 64, 64);
        EXPECT_TRUE(picRect.x0 == 8 && picRect.x1 == 56 && picRect.y0 == 10 && picRect.y1 == 54,
                    "detectPictureArea cleanly strips masked orange negative rebate");
    }

    // 4D. Tier 3 Stock-Agnostic Fallback (C-41 negative, Mono silver, E-6 slide)
    auto t3Tex = dev.createTexture({16, 16, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                    TextureUsage::Sampled | TextureUsage::CopyDst, "Tier3Dummy"});
    std::vector<float> t3Pix(16 * 16 * 4, 0.15f);
    dev.uploadTexture2D(t3Tex, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(t3Pix.data()), t3Pix.size() * sizeof(float)), 16 * 16);
    for (auto fam : {GenericFilmFamily::MaskedColorNegative, GenericFilmFamily::MonochromeSilver, GenericFilmFamily::ColorReversalSlide}) {
        ScannerConfig t3{};
        t3.tier = ScannerCalibrationTier::Tier3_StockAgnostic;
        t3.generic_family = fam;
        t3.clear_base_rgb = {0.8f, 0.4f, 0.2f};
        auto sr = scanner.scanToDevelopedFilm(t3Tex, t3);
        EXPECT_TRUE(sr.ok && sr.developed.material != nullptr, "Tier 3 stock-agnostic fallback succeeded");
        dev.destroyTexture({sr.developed.density_tex.id});
    }
    dev.destroyTexture(t3Tex);

    // 4E. THE CORE ARCHITECTURE THESIS: Producer-Agnostic Piping!
    //     Pipe SCANNED Vision3 500T -> Vision 2383 AND compare against SIMULATED Vision3 500T -> Vision 2383!
    auto scene = uploadColorCheckerScene(dev, W, H);
    auto simDev500 = simulateCleanFilm(rt, dev, scene, "vision500t", W, H, true);

    std::vector<float> scan500Pix(W * H * 4, 1.0f);
    std::array<float, 3> reb500{1.0f, 1.0f, 1.0f};
    for (size_t i = 0; i < 24; ++i) {
        auto vs = virtualScanFilmPoint(*v500->material, trueD500[i], lampLed, sensBayer, 0.0, {0, 0, 0});
        if (i == 0) reb500 = vs.clear_rebate_rgb;
        uint32_t x0 = (static_cast<uint32_t>(i) * W) / 24, x1 = (static_cast<uint32_t>(i + 1) * W) / 24;
        for (uint32_t y = 0; y < H; ++y)
            for (uint32_t x = x0; x < x1; ++x) {
                size_t off = (y * W + x) * 4;
                scan500Pix[off + 0] = vs.linear_rgb[0];
                scan500Pix[off + 1] = vs.linear_rgb[1];
                scan500Pix[off + 2] = vs.linear_rgb[2];
            }
    }
    auto scan500Tex = dev.createTexture({W, H, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                         TextureUsage::Sampled | TextureUsage::CopyDst, "Scan500For2383"});
    dev.uploadTexture2D(scan500Tex, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(scan500Pix.data()),
                                                             scan500Pix.size() * sizeof(float)), W * 16);
    ScannerConfig sc500{};
    sc500.tier = ScannerCalibrationTier::Tier2_GuidedSetup;
    sc500.target_stock_id = "vision500t";
    sc500.backlight_kind = ScannerBacklightKind::WhiteLED;
    sc500.sensor_kind = ScannerSensorKind::GenericBayerCMOS;
    sc500.clear_base_rgb = reb500;
    auto scanned500 = scanner.scanToDevelopedFilm(scan500Tex, sc500);
    EXPECT_TRUE(scanned500.ok, "scan 500T for Vision 2383 print");

    auto outSim  = dev.createTexture({W, H, 1, PixelFormat::RGBA16Float, TextureDim::Tex2D, TextureUsage::RenderTarget | TextureUsage::CopySrc, "OutSim2383"});
    auto outScan = dev.createTexture({W, H, 1, PixelFormat::RGBA16Float, TextureDim::Tex2D, TextureUsage::RenderTarget | TextureUsage::CopySrc, "OutScan2383"});
    TransmissionPrintConfig prCfg{};
    prCfg.print_id = "vision2383";
    prCfg.enable_cholesky_gh = false;
    prCfg.display.gamut = DisplayGamut::Rec2020;
    prCfg.display.transfer = DisplayTransfer::Linear;

    EXPECT_TRUE(printPipe.renderTransmissionPrintFast(simDev500, prCfg, outSim).ok, "print simulated 500T -> 2383");
    EXPECT_TRUE(printPipe.renderTransmissionPrintFast(scanned500.developed, prCfg, outScan).ok, "print scanned 500T -> 2383");
    auto pSim  = readbackLinearRec2020Patches(dev, outSim,  W, H);
    auto pScan = readbackLinearRec2020Patches(dev, outScan, W, H);
    double sumSimVsScanDe = 0.0, maxSimVsScanDe = 0.0;
    for (size_t i = 0; i < 24; ++i) {
        auto xyzA = toVec3d(rec2020ToXYZ({pSim[i].x,  pSim[i].y,  pSim[i].z}));
        auto xyzB = toVec3d(rec2020ToXYZ({pScan[i].x, pScan[i].y, pScan[i].z}));
        double de = ciede2000(xyzToLabD65(xyzA), xyzToLabD65(xyzB));
        sumSimVsScanDe += de;
        maxSimVsScanDe = std::max(maxSimVsScanDe, de);
    }
    double meanSimVsScanDe = sumSimVsScanDe / 24.0;
    EXPECT_TRUE(meanSimVsScanDe < 1.0 && maxSimVsScanDe < 2.0,
                "Scanned 500T -> Vision 2383 matches Simulated 500T -> Vision 2383 (< 1.0 mean dE00!)");

    // Also verify color_separation=0.65 keeps clean midtones exact (< 0.5 dE00 mean!) via density-adaptive blend
    {
        ScannerConfig scMidSep = sc500;
        scMidSep.color_separation = 0.65f;
        auto scSepRes = scanner.scanToDevelopedFilm(scan500Tex, scMidSep);
        EXPECT_TRUE(scSepRes.ok, "scan with density-adaptive color_separation=0.65");
        EXPECT_TRUE(printPipe.renderTransmissionPrintFast(scSepRes.developed, prCfg, outScan).ok, "print sep=0.65 -> 2383");
        auto pSep = readbackLinearRec2020Patches(dev, outScan, W, H);
        double sumSepDe = 0.0;
        for (size_t i = 0; i < 24; ++i) {
            auto xyzA = toVec3d(rec2020ToXYZ({pSim[i].x, pSim[i].y, pSim[i].z}));
            auto xyzB = toVec3d(rec2020ToXYZ({pSep[i].x, pSep[i].y, pSep[i].z}));
            sumSepDe += ciede2000(xyzToLabD65(xyzA), xyzToLabD65(xyzB));
        }
        EXPECT_TRUE((sumSepDe / 24.0) < 0.60, "Density-adaptive color_separation=0.65 preserves clean chart accuracy (<0.6 dE00)");
        dev.destroyTexture({scSepRes.developed.density_tex.id});
    }

    // 4E-b. Sample bounds regression: single dense blue-sky channel below min_sample_rgb MUST NOT
    // be misclassified as 4.0 D opaque holder, while an all-channel-dark holder pixel MUST be!
    {
        constexpr uint32_t SW = 4, SH = 1;
        std::vector<float> sbPix(SW * SH * 4, 1.0f);
        // Pixel 0: bright blue sky (R & G healthy film, ONLY B below min_sample = reb * 10^-1.5)
        sbPix[0] = reb500[0] * 0.25f; sbPix[1] = reb500[1] * 0.12f; sbPix[2] = reb500[2] * 0.015f;
        // Pixel 1: real opaque holder (all 3 channels dark)
        sbPix[4] = 0.0f; sbPix[5] = 0.0f; sbPix[6] = 0.0f;
        // Pixel 2: bare backlight (brighter than max_sample)
        sbPix[8] = reb500[0] * 5.0f; sbPix[9] = reb500[1] * 5.0f; sbPix[10] = reb500[2] * 5.0f;
        // Pixel 3: normal mid-grey film
        sbPix[12] = reb500[0] * 0.25f; sbPix[13] = reb500[1] * 0.25f; sbPix[14] = reb500[2] * 0.25f;

        auto sbTex = dev.createTexture({SW, SH, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                        TextureUsage::Sampled | TextureUsage::CopyDst, "ScanSampleBoundsTest"});
        dev.uploadTexture2D(sbTex, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(sbPix.data()),
                                                            sbPix.size() * sizeof(float)), SW * 16);
        ScannerConfig sbCfg = sc500;
        sbCfg.use_sample_bounds = true;
        const float minScale = std::pow(10.0f, -1.5f);
        sbCfg.min_sample_rgb = {reb500[0] * minScale, reb500[1] * minScale, reb500[2] * minScale};
        sbCfg.max_sample_rgb = {reb500[0] * 2.0f, reb500[1] * 2.0f, reb500[2] * 2.0f};
        sbCfg.opaque_density = 4.0f;
        auto sbRes = scanner.scanToDevelopedFilm(sbTex, sbCfg);
        EXPECT_TRUE(sbRes.ok, "scan sample bounds regression test ok");
        if (sbRes.ok) {
            std::vector<uint16_t> u16(SW * SH * 4, 0);
            dev.readbackTexture2D({sbRes.developed.density_tex.id},
                                  std::span<uint8_t>(reinterpret_cast<uint8_t*>(u16.data()), u16.size() * 2),
                                  SW * 8);
            auto unpackD = [&](uint32_t px, uint32_t ch) {
                return (static_cast<float>(u16[px * 4 + ch]) - 4369.0f) * (5.10f / 65535.0f);
            };
            const float skyR = unpackD(0, 0), skyG = unpackD(0, 1);
            const float hldR = unpackD(1, 0), hldG = unpackD(1, 1), hldB = unpackD(1, 2);
            const float bareG = unpackD(2, 1);
            EXPECT_TRUE(skyR < 1.5f && skyG < 2.0f,
                        "Single dense blue-sky channel below min_sample_rgb stays film (not 4.0 D opaque white)");
            EXPECT_TRUE(hldR > 3.0f && hldG > 3.0f && hldB > 3.0f,
                        "All-channel-dark holder pixel still classifies as opaque white");
            EXPECT_TRUE(std::abs(bareG) < 0.05f,
                        "Bare backlight above max_sample_rgb still classifies as 0.0 D black");
            dev.destroyTexture({sbRes.developed.density_tex.id});
        }
        dev.destroyTexture(sbTex);
    }

    // 4F. Also pipe SCANNED HP5+ R32Float Mono -> 2-Pass Split-Grade VC B&W Paper!
    std::vector<float> scanHp5Pix(W * H * 4, 1.0f);
    std::array<float, 3> rebHp5{1.0f, 1.0f, 1.0f};
    double maxMonoScanErr = 0.0;
    std::array<double, 24> trueDHp5{};
    for (size_t i = 0; i < 24; ++i) {
        trueDHp5[i] = simulateFilmPoint(kColorChecker2005Goldens[i].rec2020_d65, *hp5, 0.0, false).net_d[0];
        auto vs = virtualScanFilmPoint(*hp5->material, {trueDHp5[i], 0, 0, 0}, lampLed, sensBayer, 0.0, {0, 0, 0});
        if (i == 0) rebHp5 = vs.clear_rebate_rgb;
        uint32_t x0 = (static_cast<uint32_t>(i) * W) / 24, x1 = (static_cast<uint32_t>(i + 1) * W) / 24;
        for (uint32_t y = 0; y < H; ++y)
            for (uint32_t x = x0; x < x1; ++x) {
                size_t off = (y * W + x) * 4;
                scanHp5Pix[off + 0] = vs.linear_rgb[0];
                scanHp5Pix[off + 1] = vs.linear_rgb[1];
                scanHp5Pix[off + 2] = vs.linear_rgb[2];
            }
    }
    auto scanHp5Tex = dev.createTexture({W, H, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                         TextureUsage::Sampled | TextureUsage::CopyDst, "ScanHp5"});
    dev.uploadTexture2D(scanHp5Tex, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(scanHp5Pix.data()),
                                                             scanHp5Pix.size() * sizeof(float)), W * 16);
    ScannerConfig scHp5{};
    scHp5.tier = ScannerCalibrationTier::Tier2_GuidedSetup;
    scHp5.target_stock_id = "hp5plus400";
    scHp5.backlight_kind = ScannerBacklightKind::WhiteLED;
    scHp5.sensor_kind = ScannerSensorKind::GenericBayerCMOS;
    scHp5.clear_base_rgb = rebHp5;
    auto scannedHp5 = scanner.scanToDevelopedFilm(scanHp5Tex, scHp5);
    EXPECT_TRUE(scannedHp5.ok && scannedHp5.developed.material->layout == DensityLayout::MonoSilver,
                "FilmScanner Mono R32F HP5+ succeeded");
    std::vector<float> recMono(W * H);
    dev.readbackTexture2D({scannedHp5.developed.density_tex.id},
                          std::span<uint8_t>(reinterpret_cast<uint8_t*>(recMono.data()), recMono.size() * sizeof(float)), W * 4);
    for (size_t i = 0; i < 24; ++i) {
        uint32_t x = (static_cast<uint32_t>(i) * W) / 24 + (W / 48);
        maxMonoScanErr = std::max(maxMonoScanErr, std::abs(static_cast<double>(recMono[(H / 2) * W + x]) - trueDHp5[i]));
    }
    EXPECT_TRUE(maxMonoScanErr < 0.015, "FilmScanner Mono HP5+ recovery < 0.015 D");

    Spectrum81 yellowFilter{}, magentaFilter{};
    for (size_t w = 0; w < kSpectralBands; ++w) {
        float wl = kSpectralMinNm + kSpectralStepNm * static_cast<float>(w);
        yellowFilter[w]  = (wl >= 490.0f) ? 0.98f : 0.01f;
        magentaFilter[w] = (wl <= 470.0f || wl >= 600.0f) ? 0.98f : 0.01f;
    }
    std::array<VcEnlargerPassConfig, 2> splitPasses = {{
        {3200.0f, yellowFilter,  -1.0f, 0.0f, 0.0f},
        {3200.0f, magentaFilter, -1.0f, 0.0f, 0.0f}
    }};
    ReflectionPaperVcConfig vcCfg{};
    vcCfg.display.gamut = DisplayGamut::Rec2020;
    vcCfg.display.transfer = DisplayTransfer::Linear;
    EXPECT_TRUE(printPipe.renderReflectionPaperSplitGradeVC(scannedHp5.developed, vcCfg, splitPasses, outScan).ok,
                "Scanned HP5+ R32F piped directly into 2-Pass Split-Grade VC B&W Paper succeeded!");

    dev.destroyTexture({scanned500.developed.density_tex.id});
    dev.destroyTexture({scannedHp5.developed.density_tex.id});
    dev.destroyTexture(scan500Tex);
    dev.destroyTexture(scanHp5Tex);
    dev.destroyTexture(outSim);
    dev.destroyTexture(outScan);
    dev.destroyTexture(scene);

    std::printf("  [PASS] 6-Setup Scanner RT: worstNeutral=%.5f D (<0.025), worstCC24=%.5f D (<0.035) | MonoRT=%.5f D | Dense D=2.35 noise std=%.4f->%.4f | Scanned->2383 vs Sim->2383: mean=%.4f dE00, max=%.4f dE00\n",
                worstNeutralErr, worstColorErr, maxMonoScanErr, stdFull, stdReg, meanSimVsScanDe, maxSimVsScanDe);
}

void testSignedLobeNonlinearUnmixBeatsLinear(IGpuDevice& dev, const AssetPackView& pack) {
    std::cout << "--- Test 5: Signed-Lobe Broadband 33^3 Nonlinear Unmix vs Linear 3x3 Matrix ---\n";
    auto stockOpt = pack.resolveFilmStock("vision500t");
    EXPECT_TRUE(stockOpt.has_value() && stockOpt->material != nullptr, "resolve vision500t for signed-lobe unmix test");
    if (!stockOpt || !stockOpt->material) return;
    const auto& mat = *stockOpt->material;

    // Construct a realistic camera+decoder signed spectral response with negative off-diagonal lobes
    // (Generic Bayer CMOS balanced under 5500K White LED * typical camera-to-Rec.2020 color matrix).
    auto lamp   = scannerBacklightSpectrum(ScannerBacklightKind::WhiteLED);
    auto sensor = scannerSensorSensitivities(ScannerSensorKind::GenericBayerCMOS);
    std::array<Spectrum81, 3> balanced{};
    for (int c = 0; c < 3; ++c) {
        double sum = 0.0;
        for (size_t i = 0; i < kSpectralBands; ++i) sum += sensor[c][i] * lamp[i];
        double inv = (sum > 1e-12) ? (1.0 / sum) : 1.0;
        for (size_t i = 0; i < kSpectralBands; ++i) balanced[c][i] = static_cast<float>(sensor[c][i] * inv);
    }
    const double camMat[3][3] = {
        { 1.38, -0.34, -0.04},
        {-0.18,  1.32, -0.14},
        { 0.02, -0.26,  1.24}
    };
    std::array<Spectrum81, 3> signedResp{};
    for (int ch = 0; ch < 3; ++ch) {
        double sum = 0.0;
        for (size_t i = 0; i < kSpectralBands; ++i) {
            double v = (camMat[ch][0] * balanced[0][i] + camMat[ch][1] * balanced[1][i] + camMat[ch][2] * balanced[2][i]) * lamp[i];
            signedResp[ch][i] = static_cast<float>(v);
            sum += v;
        }
        for (size_t i = 0; i < kSpectralBands; ++i) signedResp[ch][i] = static_cast<float>(signedResp[ch][i] / sum);
    }

    std::array<Spectrum81, 3> dyes3 = {mat.unit_dyes[0], mat.unit_dyes[1], mat.unit_dyes[2]};
    BaseAwareDyeUnmixer unmixer(dyes3, mat.base_mask_spectrum, signedResp);
    EXPECT_TRUE(unmixer.hasNegativeWeights(), "Signed camera-decoder response preserves negative lobes");

    // Generate 27 realistic neutral + saturated highlight/shadow film density patches (D in 0.1..2.4)
    std::vector<std::array<double, 3>> trueD;
    for (double base : {0.25, 0.85, 1.65}) {
        trueD.push_back({base, base, base});
        trueD.push_back({base + 0.55, base, base});
        trueD.push_back({base, base + 0.55, base});
        trueD.push_back({base, base, base + 0.55});
        trueD.push_back({std::max(0.05, base - 0.35), base + 0.40, base + 0.15});
        trueD.push_back({base + 0.45, std::max(0.05, base - 0.30), base + 0.50});
        trueD.push_back({base + 0.50, base + 0.35, std::max(0.05, base - 0.25)});
        trueD.push_back({base + 0.15, base + 0.60, base + 0.55});
        trueD.push_back({base + 0.65, base + 0.10, base + 0.05});
    }

    // Forward scan via exact 81-band signed integral + 0.3% flare + 0.75 exposure scale
    const auto baseG = unmixer.baseIntegralDensity();
    std::array<float, 3> clearBorder{}, flare{};
    for (int c = 0; c < 3; ++c) {
        double clearLin = 0.75 * std::pow(10.0, -baseG[c]);
        flare[c] = static_cast<float>(0.003 * clearLin);
        clearBorder[c] = static_cast<float>(clearLin + flare[c]);
    }
    const uint32_t N = static_cast<uint32_t>(trueD.size());
    std::vector<float> scanPix(N * 4, 1.0f);
    std::vector<std::array<double, 3>> scanNetD(N);
    for (uint32_t i = 0; i < N; ++i) {
        auto g = unmixer.forwardGrossDensity(trueD[i]);
        for (int c = 0; c < 3; ++c) {
            scanNetD[i][c] = g[c] - baseG[c];
            scanPix[i * 4 + c] = static_cast<float>(0.75 * std::pow(10.0, -g[c]) + flare[c]);
        }
    }

    // Best-fit linear 3x3 least-squares matrix on these exact patches (upper bound on any linear 3x3 method!)
    double M[3][3] = {}, P[3][3] = {};
    for (uint32_t i = 0; i < N; ++i) {
        for (int r = 0; r < 3; ++r) {
            for (int c = 0; c < 3; ++c) {
                M[r][c] += scanNetD[i][r] * scanNetD[i][c];
                P[r][c] += trueD[i][r] * scanNetD[i][c];
            }
        }
    }
    auto solveLin = [](double A[3][3], const double b[3], double x[3]) {
        double det = A[0][0]*(A[1][1]*A[2][2]-A[1][2]*A[2][1])
                   - A[0][1]*(A[1][0]*A[2][2]-A[1][2]*A[2][0])
                   + A[0][2]*(A[1][0]*A[2][1]-A[1][1]*A[2][0]);
        x[0] = (b[0]*(A[1][1]*A[2][2]-A[1][2]*A[2][1]) - A[0][1]*(b[1]*A[2][2]-A[1][2]*b[2]) + A[0][2]*(b[1]*A[2][1]-A[1][1]*b[2])) / det;
        x[1] = (A[0][0]*(b[1]*A[2][2]-A[1][2]*b[2]) - b[0]*(A[1][0]*A[2][2]-A[1][2]*A[2][0]) + A[0][2]*(A[1][0]*b[2]-b[1]*A[2][0])) / det;
        x[2] = (A[0][0]*(A[1][1]*b[2]-b[1]*A[2][1]) - A[0][1]*(A[1][0]*b[2]-b[1]*A[2][0]) + b[0]*(A[1][0]*A[2][1]-A[1][1]*A[2][0])) / det;
    };
    std::array<float, 9> linMat{};
    for (int rec = 0; rec < 3; ++rec) {
        double row[3] = {};
        solveLin(M, P[rec], row);
        linMat[rec * 3 + 0] = static_cast<float>(row[0]);
        linMat[rec * 3 + 1] = static_cast<float>(row[1]);
        linMat[rec * 3 + 2] = static_cast<float>(row[2]);
    }

    auto scanTex = dev.createTexture({N, 1, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                      TextureUsage::Sampled | TextureUsage::CopyDst, "SignedLobeScan"});
    dev.uploadTexture2D(scanTex, {reinterpret_cast<const uint8_t*>(scanPix.data()), scanPix.size() * 4}, N * 16);

    FilmScanner scanner(dev, pack);
    EXPECT_TRUE(scanner.initPipelines(false), "FilmScanner init for signed-lobe test");

    auto evalRmsMax = [&](const ScannerConfig& cfg) {
        auto r = scanner.scanToDevelopedFilm(scanTex, cfg);
        EXPECT_TRUE(r.ok && r.developed.density_tex.valid(), "GPU scanToDevelopedFilm ok");
        std::vector<uint16_t> u16(N * 4);
        dev.readbackTexture2D({r.developed.density_tex.id}, {reinterpret_cast<uint8_t*>(u16.data()), u16.size() * 2}, N * 8);
        dev.destroyTexture({r.developed.density_tex.id});
        double sq = 0.0, mx = 0.0;
        for (uint32_t i = 0; i < N; ++i) {
            for (int c = 0; c < 3; ++c) {
                double got = (static_cast<double>(u16[i * 4 + c]) / 65535.0) * 5.10 - 0.34;
                double err = std::abs(got - trueD[i][c]);
                sq += err * err;
                mx = std::max(mx, err);
            }
        }
        return std::pair<double, double>{std::sqrt(sq / (3.0 * N)), mx};
    };

    ScannerConfig nlCfg{};
    nlCfg.tier = ScannerCalibrationTier::Tier1_PhysicallyCalibrated;
    nlCfg.target_stock_id = "vision500t";
    nlCfg.anchor_mode = BaseAnchorMode::FilmBorderRebate;
    nlCfg.clear_base_rgb = clearBorder;
    nlCfg.stray_light_rgb = flare;
    nlCfg.use_custom_effective_response = true;
    nlCfg.custom_effective_response = signedResp;
    nlCfg.uniform_separation_blend = true;
    nlCfg.color_separation = 1.0f;

    ScannerConfig linCfg = nlCfg;
    linCfg.force_linear_unmix = true;
    linCfg.use_custom_unmix_matrix = true;
    linCfg.custom_unmix_matrix = linMat;

    auto [nlRms, nlMax]   = evalRmsMax(nlCfg);
    auto [linRms, linMax] = evalRmsMax(linCfg);
    dev.destroyTexture(scanTex);

    EXPECT_TRUE(nlRms < 0.008, "Signed-lobe 33^3 nonlinear GPU unmix RMS < 0.008 D");
    EXPECT_TRUE(nlRms < linRms * 0.35, "Signed-lobe 33^3 nonlinear GPU unmix beats optimal linear 3x3 by >2.8x");
    std::printf("  [PASS] Signed-Lobe GPU Unmix: Nonlinear 33^3 RMS=%.5f D (max=%.5f D) vs Best-Fit Linear 3x3 RMS=%.5f D (max=%.5f D) [%.1fx improvement!]\n",
                nlRms, nlMax, linRms, linMax, linRms / std::max(nlRms, 1e-9));
}

void testTelecineBroadcastRealism(IGpuDevice& dev, FilmEngineRuntime& rt,
                                  OpticalPrintPipeline& printPipe, const AssetPackView&)
{
    std::cout << "\n[Phase 2] Testing Telecine Broadcast Realism (TAF neutral tracking, BS 4563 black, Rec.709 knee)...\n";
    auto srgbEnc = [](double v) noexcept -> double {
        v = std::clamp(v, 0.0, 1.0);
        return (v <= 0.0031308) ? (12.92 * v) : (1.055 * std::pow(v, 1.0 / 2.4) - 0.055);
    };
    auto yToLstar = [](double Y) noexcept -> double {
        Y = std::max(Y, 0.0);
        return (Y > 0.008856) ? (116.0 * std::cbrt(Y) - 16.0) : (903.3 * Y);
    };

    // 1. 15-stop neutral step wedge (-6..+8 EV) across colour & monochrome stocks
    constexpr uint32_t kStops = 15u;
    constexpr uint32_t W = kStops * 8u, H = 16u;
    std::vector<float> wedgePix(static_cast<size_t>(W) * H * 4u, 1.0f);
    for (uint32_t y = 0; y < H; ++y) {
        for (uint32_t x = 0; x < W; ++x) {
            const int ev = -6 + static_cast<int>(x / 8u);
            const float val = 0.18f * std::exp2(static_cast<float>(ev));
            const size_t off = (static_cast<size_t>(y) * W + x) * 4u;
            wedgePix[off + 0] = val;
            wedgePix[off + 1] = val;
            wedgePix[off + 2] = val;
            wedgePix[off + 3] = 1.0f;
        }
    }
    TextureDesc td{};
    td.width = W; td.height = H; td.depth = 1; td.dim = TextureDim::Tex2D;
    td.format = PixelFormat::RGBA32Float;
    td.usage = TextureUsage::Sampled | TextureUsage::CopyDst;
    td.debug_label = "TelecineWedge15Scene";
    auto wedgeTex = dev.createTexture(td);
    dev.uploadTexture2D(wedgeTex, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(wedgePix.data()),
                                                           wedgePix.size() * sizeof(float)), W * 16u);

    TextureDesc od = td;
    od.format = PixelFormat::RGBA16Float;
    od.usage = TextureUsage::RenderTarget | TextureUsage::CopySrc;
    od.debug_label = "TelecineWedge15Out";
    auto outTex = dev.createTexture(od);

    const std::array<const char*, 4> stocks = {"vision500t", "vision250d", "portra400", "doublex5222"};
    for (const char* stockId : stocks) {
        auto devFilm = simulateCleanFilm(rt, dev, wedgeTex, stockId, W, H, false);
        EXPECT_TRUE(devFilm.density_tex.valid(), std::string("Telecine wedge develop ") + stockId);
        if (!devFilm.density_tex.valid()) continue;

        ScanPrintConfig sc{};
        sc.is_telecine = true;
        sc.display.gamut = DisplayGamut::SRGB;
        sc.display.transfer = DisplayTransfer::Linear;
        auto pr = printPipe.renderScanPrintFast(devFilm, sc, outTex);
        EXPECT_TRUE(pr.ok, std::string("Telecine wedge render ") + stockId);

        std::vector<uint16_t> raw(static_cast<size_t>(W) * H * 4u);
        dev.readbackTexture2D(outTex, std::span<uint8_t>(reinterpret_cast<uint8_t*>(raw.data()),
                                                         raw.size() * sizeof(uint16_t)), W * 8u);

        std::array<double, kStops> L{};
        std::array<double, kStops> Y{};
        double maxSpread255 = 0.0;
        for (uint32_t i = 0; i < kStops; ++i) {
            const uint32_t x = i * 8u + 4u;
            const size_t off = (static_cast<size_t>(H / 2u) * W + x) * 4u;
            const double r = halfToFloat(raw[off + 0]);
            const double g = halfToFloat(raw[off + 1]);
            const double b = halfToFloat(raw[off + 2]);
            Y[i] = 0.2126 * r + 0.7152 * g + 0.0722 * b;
            L[i] = yToLstar(Y[i]);
            const int ev = -6 + static_cast<int>(i);
            if (ev >= -4 && ev <= 6) {
                const double sr = srgbEnc(r) * 255.0;
                const double sg = srgbEnc(g) * 255.0;
                const double sb = srgbEnc(b) * 255.0;
                maxSpread255 = std::max(maxSpread255, std::max({sr, sg, sb}) - std::min({sr, sg, sb}));
            }
        }
        bool monoInc = true;
        for (uint32_t i = 1; i < kStops; ++i) {
            if (Y[i] <= Y[i - 1]) monoInc = false;
        }
        const double gammaMid = std::log10(std::max(Y[7], 1e-6) / std::max(Y[5], 1e-6)) / (2.0 * std::log10(2.0));
        const double dSh = L[4] - L[2]; // -2 EV minus -4 EV
        const double spreadTol = (std::strcmp(stockId, "doublex5222") == 0) ? 1.0 : 4.0;
        EXPECT_TRUE(L[0] < 4.0, std::string("Telecine grounded broadcast black L*<4 on ") + stockId);
        EXPECT_TRUE(dSh > 9.5, std::string("Telecine open shadows L*(-2)-L*(-4)>9.5 on ") + stockId);
        EXPECT_TRUE(L[6] > 47.5 && L[6] < 52.0, std::string("Telecine mid-grey anchor near L*50 on ") + stockId);
        EXPECT_TRUE(Y[kStops - 1] < 0.996, std::string("Telecine +8 EV highlight knee unclipped on ") + stockId);
        EXPECT_TRUE(monoInc, std::string("Telecine tone scale strictly monotonic -6..+8 EV on ") + stockId);
        EXPECT_TRUE(maxSpread255 <= spreadTol, std::string("Telecine TAF D65 neutral tracking -4..+6 EV on ") + stockId);
        if (std::strcmp(stockId, "vision500t") == 0 || std::strcmp(stockId, "vision250d") == 0) {
            EXPECT_TRUE(gammaMid > 1.05 && gammaMid < 1.35, std::string("Telecine BT.1886 system gamma on ") + stockId);
        }
        std::printf("  [PASS] Telecine %s: L*(-6)=%.1f dSh=%.1f L*(0)=%.1f L*(+2)=%.1f L*(+8)=%.1f g_mid=%.2f maxΔ=%.1f/255\n",
                    stockId, L[0], dSh, L[6], L[8], L[14], gammaMid, maxSpread255);
    }
    dev.destroyTexture(outTex);
    dev.destroyTexture(wedgeTex);

    // 2. ColorChecker 24 patches on vision500t: legal Rec.709 primaries (no channel-0 clip) & neutral grey ramp
    constexpr uint32_t CW = 192u, CH = 16u;
    auto ccScene = uploadColorCheckerScene(dev, CW, CH);
    TextureDesc ccOd = od;
    ccOd.width = CW; ccOd.height = CH; ccOd.debug_label = "TelecineCC24Out";
    auto ccOut = dev.createTexture(ccOd);
    auto ccFilm = simulateCleanFilm(rt, dev, ccScene, "vision500t", CW, CH, false);
    if (ccFilm.density_tex.valid()) {
        ScanPrintConfig sc{};
        sc.is_telecine = true;
        sc.display.gamut = DisplayGamut::SRGB;
        sc.display.transfer = DisplayTransfer::Linear;
        auto pr = printPipe.renderScanPrintFast(ccFilm, sc, ccOut);
        EXPECT_TRUE(pr.ok, "Telecine ColorChecker render");
        auto patches = readbackLinearRec2020Patches(dev, ccOut, CW, CH);
        double maxNeutralSpread = 0.0;
        for (int p = 18; p <= 23; ++p) {
            const double sr = srgbEnc(patches[p].x) * 255.0;
            const double sg = srgbEnc(patches[p].y) * 255.0;
            const double sb = srgbEnc(patches[p].z) * 255.0;
            maxNeutralSpread = std::max(maxNeutralSpread, std::max({sr, sg, sb}) - std::min({sr, sg, sb}));
        }
        double minPrimaryCh = 1.0, maxPrimaryCh = 0.0;
        for (int p : {6, 12, 13, 14, 15, 16, 17}) {
            minPrimaryCh = std::min(minPrimaryCh, std::min({patches[p].x, patches[p].y, patches[p].z}));
            maxPrimaryCh = std::max(maxPrimaryCh, std::max({patches[p].x, patches[p].y, patches[p].z}));
        }
        EXPECT_TRUE(maxNeutralSpread <= 4.0, "Telecine CC24 White..Black neutral spread <= 4/255");
        EXPECT_TRUE(minPrimaryCh > 0.002, "Telecine CC24 saturated primaries never hard-clip to zero");
        EXPECT_TRUE(maxPrimaryCh < 0.98, "Telecine CC24 saturated primaries stay below 100 IRE clip");
        std::printf("  [PASS] Telecine CC24 (vision500t): neutralMaxΔ=%.1f/255, primaryRange=[%.4f, %.4f]\n",
                    maxNeutralSpread, minPrimaryCh, maxPrimaryCh);
    }
    dev.destroyTexture(ccOut);
    dev.destroyTexture(ccScene);
}

} // namespace

int main(int argc, char** argv) {
    if (argc < 3) {
        std::cerr << "Usage: " << argv[0] << " <pack.ffpack> <metal_shader_dir>\n";
        return 2;
    }
    auto pack = AssetPackView::loadFile(argv[1]);
    if (!pack) {
        std::cerr << "Failed to load AssetPack: " << argv[1] << "\n";
        return 2;
    }

    auto dev = createTestDevice(argv[2]);
    if (!dev) {
        std::cerr << "Failed to initialize Metal GPU device\n";
        return 2;
    }

    FilmEngineRuntime rt(*dev, *pack);
    if (!rt.prewarmPipelines(false)) {
        std::cerr << "Failed to prewarm Phase 1A pipelines\n";
        return 2;
    }
    OpticalPrintPipeline printPipe(*dev, *pack, rt.lutCache(), rt.transientPool());
    if (!printPipe.initPipelines(false)) {
        std::cerr << "Failed to initialize Phase 2 OpticalPrintPipeline\n";
        return 2;
    }

    testFilmStatsAndOutputSolvers(*dev, rt, printPipe, *pack);
    testTransmissionPrintFastSpatialAndIntermediate(*dev, rt, printPipe, *pack);
    testReflectionPaperRA4AndSplitGradeVC(*dev, rt, printPipe, *pack);
    testFilmScannerAllTiersAndProducerAgnosticPrint(*dev, rt, printPipe, *pack);
    testSignedLobeNonlinearUnmixBeatsLinear(*dev, *pack);
    testTelecineBroadcastRealism(*dev, rt, printPipe, *pack);

    // B2: 3072x2048 developToOwnedFilm + Vision 2383 fast print with OutputEffects ON stays strictly < 256 MB!
    {
        constexpr uint32_t BW = 3072, BH = 2048;
        auto bigScene = dev->createTexture({BW, BH, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                            TextureUsage::Sampled | TextureUsage::CopyDst, "Big2383Scene"});
        auto bigOut   = dev->createTexture({BW, BH, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                            TextureUsage::RenderTarget | TextureUsage::CopySrc, "Big2383Out"});
        rt.clearDevelopedCache();
        rt.transientPool().purge();
        uint64_t callerBytes = dev->allocatedTextureBytes() + dev->allocatedBufferBytes();
        dev->resetPeakTextureBytes();

        RenderRequest devReq{};
        devReq.scene_tex = bigScene;
        devReq.simulate.stock_id = "vision500t";
        auto dr = rt.developToOwnedFilm(devReq);
        EXPECT_TRUE(dr.ok && dr.developed.density_tex.valid(), "3072x2048 developToOwnedFilm for 2383 effects");
        if (dr.ok && dr.developed.density_tex.valid()) {
            TransmissionPrintConfig pCfg{};
            pCfg.print_id = "vision2383";
            OutputEffectsControls fx{};
            fx.sharpen_amount   = 0.5f;
            fx.clarity_amount   = 0.2f;
            fx.sharpen_sigma_px = 1.2f;
            auto pr = printPipe.renderTransmissionPrintFast(dr.developed, pCfg, bigOut, fx);
            uint64_t peakTotal = dev->peakTextureBytes();
            uint64_t engPeak   = (peakTotal > callerBytes) ? (peakTotal - callerBytes) : 0;
            EXPECT_TRUE(pr.ok && engPeak < 256ull * 1024 * 1024,
                        "B2: 3072x2048 developToOwnedFilm + 2383 fast w/ OutputEffects ON stays < 256 MB engine VRAM");
            std::printf("  [PASS] 3072x2048 2383 Fast w/ Effects ON Engine VRAM = %.1f MB (< 256 MB)\n",
                        engPeak / (1024.0 * 1024.0));
            dev->destroyTexture({dr.developed.density_tex.id});
        }
        dev->destroyTexture(bigOut);
        dev->destroyTexture(bigScene);
    }

    if (g_failures > 0) {
        std::cerr << "\n[PHASE 2 RESULT] FAILED with " << g_failures << " failure(s).\n";
        return 1;
    }
    std::cout << "\n[PHASE 2 RESULT] ALL OPTICAL PRINT, SOLVER & 3-TIER SCANNER TESTS PASSED (0 failures).\n";
    return 0;
}
