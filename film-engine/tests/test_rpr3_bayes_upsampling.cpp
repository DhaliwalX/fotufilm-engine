// End-to-end verification suite for RPR3 (Vogel-Bayes) Tier 1A 3D Relative-Ceiling Manifold
// and Tier 1B GPU Sensor-Native Direct Inversion (BuildBayesExposureLUT.slang) on Apple Metal.

#include "test_gpu.hpp"

#include "film/assets/json_value.hpp"
#include "film/assets/pack_loader.hpp"
#include "film/assets/reflectance_prior.hpp"
#include "film/assets/spectral.hpp"
#include "film/capi/film_capi.h"
#include "film/compute/backend.hpp"
#include "film/graph/gpu_params.hpp"
#include "film/graph/spectral_lut_cache.hpp"
#include "film/session/sessions.hpp"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <sstream>
#include <string>
#include <vector>

using namespace film::assets;
using namespace film::compute;
using namespace film::core;
using namespace film::graph;
using namespace film::session;

namespace {

int g_fail = 0;

void check(bool cond, const char* msg) {
    if (!cond) {
        std::fprintf(stderr, "[FAIL] %s\n", msg);
        ++g_fail;
    } else {
        std::printf("[PASS] %s\n", msg);
    }
}

std::array<double, 3> spectrumToRec2020D65(const Spectrum81& spec) {
    const auto& xBar = cieXBar();
    const auto& yBar = cieYBar();
    const auto& zBar = cieZBar();
    const auto& d65  = illuminantD65Norm();
    double X = 0.0, Y = 0.0, Z = 0.0;
    for (size_t i = 0; i < kSpectralBands; ++i) {
        const double l = static_cast<double>(spec[i]) * static_cast<double>(d65[i]);
        X += l * static_cast<double>(xBar[i]);
        Y += l * static_cast<double>(yBar[i]);
        Z += l * static_cast<double>(zBar[i]);
    }
    return xyzToRec2020({X, Y, Z});
}

bool loadCameraProfileJson(const char* path, std::array<Spectrum81, 3>& out_ssf) {
    std::ifstream ifs(path);
    if (!ifs) return false;
    std::ostringstream ss;
    ss << ifs.rdbuf();
    JsonValue root;
    std::string err;
    if (!JsonValue::parse(ss.str(), root, err)) return false;
    const JsonValue* sd = root.find("spectral_data");
    if (!sd) return false;
    const JsonValue* data = sd->find("data");
    if (!data) return false;
    const JsonValue* mainNode = data->find("main");
    if (!mainNode) return false;

    for (size_t i = 0; i < kSpectralBands; ++i) {
        const std::string key = std::to_string(380u + 5u * i);
        const JsonValue* arr = mainNode->find(key);
        if (!arr || !arr->isArray() || arr->array().size() < 3) return false;
        for (int c = 0; c < 3; ++c) {
            out_ssf[c][i] = std::max(static_cast<float>(arr->array()[c].number()), 0.0f);
        }
    }
    return true;
}

} // namespace

int main(int argc, char** argv) {
    if (argc < 5) {
        std::fprintf(stderr, "Usage: %s <pack.ffpack> <shader_dir> <rpr3.coeff> <sony_a7m4.json>\n", argv[0]);
        return 2;
    }
    const char* packPath   = argv[1];
    const char* shaderDir  = argv[2];
    const char* priorPath  = argv[3];
    const char* camPath    = argv[4];

    // 1. Load & validate RPR3 binary asset
    auto prior = ReflectancePriorRPR1::loadFile(priorPath);
    check(prior != nullptr, "RPR3 prior file loads cleanly");
    if (!prior) return 1;

    check(prior->isRPR3() && prior->formatVersion() == 3u, "Loaded prior is format version 3 (RPR3)");
    check(prior->dimension() == 49u && prior->albedoDimension() == 10u, "RPR3 geometry is 49x49x10");
    check(prior->sourceCount() >= 30000u, "RPR3 permissive training corpus >= 30,000 spectra");
    check(prior->generativePrior().valid(), "RPR3 trailing generative prior block unpacks cleanly");
    check(prior->generativePrior().expert_count == 14u && prior->generativePrior().subspace_rank == 16u,
          "RPR3 generative prior has M=14 experts and R=16 shared subspace");

    // Reject truncated buffer
    std::ifstream ifs(priorPath, std::ios::binary | std::ios::ate);
    const size_t fileLen = static_cast<size_t>(ifs.tellg());
    std::vector<uint8_t> raw(fileLen);
    ifs.seekg(0, std::ios::beg);
    ifs.read(reinterpret_cast<char*>(raw.data()), static_cast<std::streamsize>(fileLen));
    check(ReflectancePriorRPR1::loadBuffer(std::span<const uint8_t>(raw.data(), fileLen - 4)) == nullptr,
          "RPR3 rejects truncated buffer");

    // 2. Physical invariants: exact flat neutral, exact D65 colorimetry, strict [0, 1] passivity, cross-seam continuity
    {
        bool allFlat = true;
        for (float g : {0.02f, 0.18f, 0.25f, 0.50f, 1.0f}) {
            const Spectrum81 sp = prior->evalReflectance({g, g, g});
            for (size_t i = 0; i < kSpectralBands; ++i) {
                if (!std::isfinite(sp[i]) || std::abs(sp[i] - g) > 2e-5f) {
                    allFlat = false;
                    std::fprintf(stderr, "  neutral drift g=%.2f band=%zu val=%.6f\n", g, i, sp[i]);
                    break;
                }
            }
        }
        check(allFlat, "RPR3 neutral recovery [0.02..1.0] is spectrally flat (< 2e-5)");

        const std::array<std::array<float, 3>, 6> anchors = {{
            {0.25f, 0.04f, 0.03f},
            {0.06f, 0.25f, 0.09f},
            {0.05f, 0.08f, 0.25f},
            {0.25f, 0.18f, 0.02f},
            {0.11f, 0.02f, 0.25f},
            {0.17f, 0.25f, 0.22f},
        }};
        bool allExact = true;
        for (const auto& c : anchors) {
            const Spectrum81 sp = prior->evalReflectance(c);
            const auto rec = spectrumToRec2020D65(sp);
            for (size_t i = 0; i < kSpectralBands; ++i) {
                if (sp[i] < -1e-6f || sp[i] > 1.0f + 1e-4f) allExact = false;
            }
            for (int ch = 0; ch < 3; ++ch) {
                if (std::abs(rec[ch] - static_cast<double>(c[ch])) > 3e-4) {
                    allExact = false;
                    std::fprintf(stderr, "  anchor mismatch c=(%.2f,%.2f,%.2f) ch=%d rec=%.6f\n",
                                 c[0], c[1], c[2], ch, rec[ch]);
                }
            }
        }
        check(allExact, "RPR3 anchor recovery is strictly passive [0,1] and matches D65 Rec.2020 (< 3e-4)");

        const float eps = 1e-5f;
        const Spectrum81 below = prior->evalReflectance({0.25f, 0.25f - eps, 0.08f});
        const Spectrum81 above = prior->evalReflectance({0.25f - eps, 0.25f, 0.08f});
        float maxSeamDiff = 0.0f;
        for (size_t i = 0; i < kSpectralBands; ++i) {
            maxSeamDiff = std::max(maxSeamDiff, std::abs(below[i] - above[i]));
        }
        std::printf("  RPR3 cross-seam max band diff = %.6f\n", maxSeamDiff);
        check(maxSeamDiff < 5e-4f, "RPR3 cross-seam face tie is continuous (< 5e-4)");
    }

    // 3. GPU Tier 1A & Tier 1B verification via Metal RenderContext + FilmCAPI
    ff_context_desc_t cdesc{};
    cdesc.backend = test_gpu_backend(shaderDir);
    cdesc.compiled_shader_dir = shaderDir;
    cdesc.initial_pack_path = packPath;
    ff_context_t ctx = nullptr;
    check(ff_context_create(&cdesc, &ctx) == FF_OK && ctx != nullptr,
          "Created Vogel Metal CAPI context");
    if (!ctx) return 1;

    check(ff_context_load_reflectance_prior(ctx, priorPath) == FF_OK,
          "Loaded RPR3 prior into Vogel Metal CAPI context");

    // 3a. Tier 1A StillSession vs StreamSession parity with RPR3 3D 97x97x30 ExposureLUT
    const uint32_t W = 64u, H = 64u;
    std::vector<float> scene(static_cast<size_t>(W) * H * 4u, 0.0f);
    for (uint32_t y = 0; y < H; ++y) {
        for (uint32_t x = 0; x < W; ++x) {
            const size_t idx = (static_cast<size_t>(y) * W + x) * 4u;
            if (y < 16u) {
                // Neutral ramp from dark 0.02 to HDR specular 3.0 (tests passive + C1 emission blend!)
                const float g = 0.02f * std::pow(150.0f, static_cast<float>(x) / static_cast<float>(W - 1u));
                scene[idx + 0] = g; scene[idx + 1] = g; scene[idx + 2] = g; scene[idx + 3] = 1.0f;
            } else if (y < 32u) {
                scene[idx + 0] = 0.18f; scene[idx + 1] = 0.18f; scene[idx + 2] = 0.18f; scene[idx + 3] = 1.0f;
            } else if (y < 48u) {
                const float t = static_cast<float>(x) / static_cast<float>(W - 1u);
                scene[idx + 0] = 0.35f * (1.0f - t) + 0.04f * t;
                scene[idx + 1] = 0.06f * (1.0f - t) + 0.28f * t;
                scene[idx + 2] = 0.05f * (1.0f - t) + 0.08f * t;
                scene[idx + 3] = 1.0f;
            } else if (y < 56u) {
                const float t = static_cast<float>(x) / static_cast<float>(W - 1u);
                scene[idx + 0] = 0.06f + 0.35f * t;
                scene[idx + 1] = 0.14f + 0.18f * t;
                scene[idx + 2] = 0.32f * (1.0f - t) + 0.12f * t;
                scene[idx + 3] = 1.0f;
            } else if (x < 32u) {
                // Face-1 yellow (G dominant, high R, low B -> catches Face-1 (u,v) axis swaps!)
                scene[idx + 0] = 0.45f; scene[idx + 1] = 0.55f; scene[idx + 2] = 0.03f; scene[idx + 3] = 1.0f;
            } else {
                // Face-1 cyan (G dominant, low R, high B -> catches Face-1 (u,v) axis swaps!)
                scene[idx + 0] = 0.03f; scene[idx + 1] = 0.55f; scene[idx + 2] = 0.45f; scene[idx + 3] = 1.0f;
            }
        }
    }

    ff_surface_t inSurf = nullptr, outStill = nullptr, outStream = nullptr, outTier1B = nullptr;
    ff_host_buffer_view_t inView{scene.data(), W, H, W * 16u, FF_FMT_RGBA32_FLOAT, 0u};
    check(ff_surface_upload_host(ctx, &inView, &inSurf) == FF_OK && inSurf != nullptr,
          "Uploaded synthetic scene to RGBA32F GPU surface");
    check(ff_surface_create(ctx, W, H, FF_FMT_RGBA32_FLOAT,
                            FF_USAGE_RENDER_TARGET | FF_USAGE_STORAGE | FF_USAGE_COPY_SRC, &outStill) == FF_OK,
          "Created Tier 1A Still output surface");
    check(ff_surface_create(ctx, W, H, FF_FMT_RGBA32_FLOAT,
                            FF_USAGE_RENDER_TARGET | FF_USAGE_STORAGE | FF_USAGE_COPY_SRC, &outStream) == FF_OK,
          "Created Tier 1A Stream output surface");
    check(ff_surface_create(ctx, W, H, FF_FMT_RGBA32_FLOAT,
                            FF_USAGE_RENDER_TARGET | FF_USAGE_STORAGE | FF_USAGE_COPY_SRC, &outTier1B) == FF_OK,
          "Created Tier 1B output surface");

    ff_session_still_t stillSess = nullptr;
    check(ff_session_still_create(ctx, 512u, &stillSess) == FF_OK && stillSess != nullptr, "Created StillSession");

    ff_graph_desc_t gdesc{};
    ff_graph_desc_init_default(&gdesc);
    gdesc.stock_id         = "vision500t";
    gdesc.medium           = FF_MEDIUM_DIGITAL_OUTPUT;
    gdesc.enable_mtf       = 0;
    gdesc.enable_halation  = 0;
    gdesc.enable_dir       = 0;
    gdesc.enable_grain     = 0;
    gdesc.display_gamut    = FF_GAMUT_REC2020;
    gdesc.display_transfer = FF_TRANSFER_LINEAR;

    ff_still_render_result_t sres{};
    check(ff_still_render(stillSess, inSurf, 0x12345678ULL, &gdesc, nullptr, outStill, &sres) == FF_OK,
          "Rendered Tier 1A StillSession with RPR3 3D 97x97x30 ExposureLUT");

    std::vector<float> stillPx(static_cast<size_t>(W) * H * 4u, 0.0f);
    ff_host_buffer_view_t stillView{stillPx.data(), W, H, W * 16u, FF_FMT_RGBA32_FLOAT, 0u};
    check(ff_surface_readback_host(ctx, outStill, &stillView) == FF_OK, "Downloaded Tier 1A Still output");

    // StreamSession with identical settings (uses FP16 hardware trilinear `sampleExposureLUT3DFast`!)
    ff_session_stream_t streamSess = nullptr;
    check(ff_session_stream_create(ctx, &streamSess) == FF_OK && streamSess != nullptr, "Created StreamSession");

    ff_stream_desc_t stdesc{};
    ff_stream_desc_init_default(&stdesc);
    stdesc.stock_id                = "vision500t";
    stdesc.medium                  = FF_MEDIUM_DIGITAL_OUTPUT;
    stdesc.enable_mtf              = 0;
    stdesc.enable_halation         = 0;
    stdesc.enable_dir              = 0;
    stdesc.enable_grain            = 0;
    stdesc.enable_temporal_stats   = 0;
    stdesc.apply_ema_auto_exposure = 0;
    stdesc.display_gamut           = FF_GAMUT_REC2020;
    stdesc.display_transfer        = FF_TRANSFER_LINEAR;

    check(ff_stream_prepare(streamSess, W, H, FF_FMT_RGBA32_FLOAT, &stdesc) == FF_OK,
          "Prepared StreamSession with RPR3 3D FP16 hardware trilinear ExposureLUT");

    ff_stream_frame_result_t fres{};
    check(ff_stream_render(streamSess, inSurf, &stdesc, outStream, &fres) == FF_OK,
          "Rendered StreamSession frame with RPR3 3D FP16 ExposureLUT");

    std::vector<float> streamPx(static_cast<size_t>(W) * H * 4u, 0.0f);
    ff_host_buffer_view_t streamView{streamPx.data(), W, H, W * 16u, FF_FMT_RGBA32_FLOAT, 0u};
    check(ff_surface_readback_host(ctx, outStream, &streamView) == FF_OK, "Downloaded Tier 1A Stream output");

    float maxStillStreamDiff = 0.0f;
    bool allFiniteOut = true;
    for (size_t i = 0; i < static_cast<size_t>(W) * H; ++i) {
        for (int c = 0; c < 3; ++c) {
            const float a = stillPx[i * 4u + c];
            const float b = streamPx[i * 4u + c];
            if (!std::isfinite(a) || !std::isfinite(b) || a < 0.0f || b < 0.0f) allFiniteOut = false;
            maxStillStreamDiff = std::max(maxStillStreamDiff, std::abs(a - b));
        }
    }
    std::printf("  Tier 1A Still vs Stream (FP16 trilinear) max RGB diff = %.6f\n", maxStillStreamDiff);
    check(allFiniteOut, "Tier 1A Still and Stream outputs are finite and non-negative");
    check(maxStillStreamDiff < 0.015f, "Tier 1A Still vs Stream (FP16 trilinear) parity < 0.015 linear");

    // 4. Tier 1B GPU Sensor-Native Direct Inversion (Sony A7 IV + 2856K tungsten)
    std::array<Spectrum81, 3> sonySsf{};
    check(loadCameraProfileJson(camPath, sonySsf), "Loaded measured Sony A7 IV 81-band SSF profile");

    float ssfFlat[3 * kSpectralBands];
    for (int c = 0; c < 3; ++c) {
        for (size_t i = 0; i < kSpectralBands; ++i) {
            ssfFlat[static_cast<size_t>(c) * kSpectralBands + i] = sonySsf[c][i];
        }
    }

    ff_graph_desc_t t1bDesc = gdesc;
    t1bDesc.camera_ssf_3x81           = ssfFlat;
    t1bDesc.capture_illuminant_kelvin = 2856.0f;
    t1bDesc.input_is_camera_linear    = 1;

    ff_still_render_result_t t1bRes{};
    check(ff_still_render(stillSess, inSurf, 0x12345678ULL, &t1bDesc, nullptr, outTier1B, &t1bRes) == FF_OK,
          "Rendered Tier 1B GPU Sensor-Native Direct Inversion (Sony A7 IV @ 2856K)");
    std::printf("  Tier 1B first-build+render GPU ms = %.2f ms\n", t1bRes.total_gpu_ms);

    // Second render should hit LRU cache!
    ff_still_render_result_t t1bRes2{};
    check(ff_still_render(stillSess, inSurf, 0x12345678ULL, &t1bDesc, nullptr, outTier1B, &t1bRes2) == FF_OK,
          "Rendered Tier 1B cached second frame cleanly");

    std::vector<float> t1bPx(static_cast<size_t>(W) * H * 4u, 0.0f);
    ff_host_buffer_view_t t1bView{t1bPx.data(), W, H, W * 16u, FF_FMT_RGBA32_FLOAT, 0u};
    check(ff_surface_readback_host(ctx, outTier1B, &t1bView) == FF_OK, "Downloaded Tier 1B output");

    bool t1bFinite = true;
    for (size_t i = 0; i < static_cast<size_t>(W) * H * 4u; ++i) {
        if (!std::isfinite(t1bPx[i]) || t1bPx[i] < 0.0f) t1bFinite = false;
    }
    check(t1bFinite, "Tier 1B GPU output is strictly finite and non-negative");

    // Mid-grey row (y=24, x=32): neutral (0.18, 0.18, 0.18) in Tier 1B must match neutral (0.18, 0.18, 0.18) in Tier 1A!
    const size_t midIdx = (24u * W + 32u) * 4u;
    const float midDiff = std::max({
        std::abs(t1bPx[midIdx + 0] - stillPx[midIdx + 0]),
        std::abs(t1bPx[midIdx + 1] - stillPx[midIdx + 1]),
        std::abs(t1bPx[midIdx + 2] - stillPx[midIdx + 2])
    });
    std::printf("  Tier 1B vs Tier 1A neutral 18%% grey output: T1B=(%.4f,%.4f,%.4f) T1A=(%.4f,%.4f,%.4f) diff=%.6f\n",
                t1bPx[midIdx + 0], t1bPx[midIdx + 1], t1bPx[midIdx + 2],
                stillPx[midIdx + 0], stillPx[midIdx + 1], stillPx[midIdx + 2], midDiff);
    check(midDiff < 2e-3f, "Tier 1B preserves exact neutral 18% grey balance matching Tier 1A (< 2e-3)");

    // Chromatic patches must genuinely differ from Tier 1A (proving camera-native inversion ran!)
    const size_t redIdx = (40u * W + 4u) * 4u;
    const float chromaDiff = std::max({
        std::abs(t1bPx[redIdx + 0] - stillPx[redIdx + 0]),
        std::abs(t1bPx[redIdx + 1] - stillPx[redIdx + 1]),
        std::abs(t1bPx[redIdx + 2] - stillPx[redIdx + 2])
    });
    std::printf("  Tier 1B vs Tier 1A saturated red response diff = %.4f\n", chromaDiff);
    check(chromaDiff > 1e-3f, "Tier 1B sensor-native path produces distinct camera-conditioned spectral exposure");

    // Face-1 yellow vs cyan chromaticity orientation check (catches cyclic (z,x) vs (x,z) axis swaps!)
    const size_t yelIdx = (60u * W + 16u) * 4u;
    const size_t cynIdx = (60u * W + 48u) * 4u;
    check(stillPx[yelIdx + 0] > stillPx[yelIdx + 2] * 1.5f,
          "Tier 1A Still Face-1 yellow keeps R >> B (cyclic u,v orientation)");
    check(stillPx[cynIdx + 2] > stillPx[cynIdx + 0] * 1.5f,
          "Tier 1A Still Face-1 cyan keeps B >> R (cyclic u,v orientation)");
    check(streamPx[yelIdx + 0] > streamPx[yelIdx + 2] * 1.5f,
          "Tier 1A Stream Face-1 yellow keeps R >> B (cyclic u,v orientation)");
    check(streamPx[cynIdx + 2] > streamPx[cynIdx + 0] * 1.5f,
          "Tier 1A Stream Face-1 cyan keeps B >> R (cyclic u,v orientation)");
    check(t1bPx[yelIdx + 0] > t1bPx[yelIdx + 2] * 1.5f,
          "Tier 1B GPU Face-1 yellow keeps R >> B (cyclic u,v orientation)");
    check(t1bPx[cynIdx + 2] > t1bPx[cynIdx + 0] * 1.5f,
          "Tier 1B GPU Face-1 cyan keeps B >> R (cyclic u,v orientation)");

    // 5. Tier 1B Mode 2 (Rec.2020 input -> exact camera_to_rec2020^{-1} -> Camera-Linear Bayes LUT)
    // Transform our camera-linear `scene` into Rec.2020 using M_cam(2856K) and verify Mode 2
    // recovers Mode 1 bit-tightly (both with explicit camera_to_rec2020_3x3 and with auto-fit).
    const Spectrum81 cap2856 = illuminantAtLocusNorm(2856.0f);
    const std::array<float, 9> mRecToCam = fitRec2020ToCameraMatrix(sonySsf, cap2856, prior.get());
    std::array<float, 9> mCamToRec{};
    check(invertWhitePreserving3x3(mRecToCam.data(), mCamToRec),
          "Inverted fitted Rec.2020->Camera matrix to Camera->Rec.2020 cleanly");

    std::vector<float> sceneRec2020(static_cast<size_t>(W) * H * 4u, 0.0f);
    for (size_t i = 0; i < static_cast<size_t>(W) * H; ++i) {
        const float qr = scene[i * 4u + 0u];
        const float qg = scene[i * 4u + 1u];
        const float qb = scene[i * 4u + 2u];
        sceneRec2020[i * 4u + 0u] = mCamToRec[0] * qr + mCamToRec[1] * qg + mCamToRec[2] * qb;
        sceneRec2020[i * 4u + 1u] = mCamToRec[3] * qr + mCamToRec[4] * qg + mCamToRec[5] * qb;
        sceneRec2020[i * 4u + 2u] = mCamToRec[6] * qr + mCamToRec[7] * qg + mCamToRec[8] * qb;
        sceneRec2020[i * 4u + 3u] = 1.0f;
    }

    ff_surface_t inSurfRec2020 = nullptr, outMode2 = nullptr, outMode2Auto = nullptr;
    ff_surface_t outStreamT1B1 = nullptr, outStreamT1B2 = nullptr, outLeakT1B = nullptr;
    ff_host_buffer_view_t inRecView{sceneRec2020.data(), W, H, W * 16u, FF_FMT_RGBA32_FLOAT, 0u};
    check(ff_surface_upload_host(ctx, &inRecView, &inSurfRec2020) == FF_OK && inSurfRec2020 != nullptr,
          "Uploaded M_cam*q_cam Rec.2020 scene for Tier 1B Mode 2");
    check(ff_surface_create(ctx, W, H, FF_FMT_RGBA32_FLOAT,
                            FF_USAGE_RENDER_TARGET | FF_USAGE_STORAGE | FF_USAGE_COPY_SRC, &outMode2) == FF_OK,
          "Created Tier 1B Mode 2 output surface");
    check(ff_surface_create(ctx, W, H, FF_FMT_RGBA32_FLOAT,
                            FF_USAGE_RENDER_TARGET | FF_USAGE_STORAGE | FF_USAGE_COPY_SRC, &outMode2Auto) == FF_OK,
          "Created Tier 1B Mode 2 auto-fit output surface");
    check(ff_surface_create(ctx, W, H, FF_FMT_RGBA32_FLOAT,
                            FF_USAGE_RENDER_TARGET | FF_USAGE_STORAGE | FF_USAGE_COPY_SRC, &outStreamT1B1) == FF_OK,
          "Created StreamSession Tier 1B Mode 1 output surface");
    check(ff_surface_create(ctx, W, H, FF_FMT_RGBA32_FLOAT,
                            FF_USAGE_RENDER_TARGET | FF_USAGE_STORAGE | FF_USAGE_COPY_SRC, &outStreamT1B2) == FF_OK,
          "Created StreamSession Tier 1B Mode 2 output surface");
    check(ff_surface_create(ctx, W, H, FF_FMT_RGBA32_FLOAT,
                            FF_USAGE_RENDER_TARGET | FF_USAGE_STORAGE | FF_USAGE_COPY_SRC, &outLeakT1B) == FF_OK,
          "Created Tier 1B Light-Leak output surface");

    ff_graph_desc_t t1bMode2 = gdesc;
    t1bMode2.camera_ssf_3x81           = ssfFlat;
    t1bMode2.capture_illuminant_kelvin = 2856.0f;
    t1bMode2.input_is_camera_linear    = 0;
    t1bMode2.camera_to_rec2020_3x3     = mCamToRec.data();

    ff_still_render_result_t m2Res{};
    check(ff_still_render(stillSess, inSurfRec2020, 0x22345678ULL, &t1bMode2, nullptr, outMode2, &m2Res) == FF_OK,
          "Rendered Tier 1B Mode 2 (Rec.2020 + explicit camera_to_rec2020_3x3)");

    std::vector<float> m2Px(static_cast<size_t>(W) * H * 4u, 0.0f);
    ff_host_buffer_view_t m2View{m2Px.data(), W, H, W * 16u, FF_FMT_RGBA32_FLOAT, 0u};
    check(ff_surface_readback_host(ctx, outMode2, &m2View) == FF_OK, "Downloaded Tier 1B Mode 2 output");

    float maxMode1VsMode2 = 0.0f;
    for (size_t i = 0; i < static_cast<size_t>(W) * H; ++i) {
        for (int c = 0; c < 3; ++c) {
            maxMode1VsMode2 = std::max(maxMode1VsMode2, std::abs(m2Px[i * 4u + c] - t1bPx[i * 4u + c]));
        }
    }
    std::printf("  Tier 1B Mode 2 (explicit matrix) vs Mode 1 max RGB diff = %.6f\n", maxMode1VsMode2);
    check(maxMode1VsMode2 < 2e-3f, "Tier 1B Mode 2 matches Mode 1 to < 2e-3 across all 4096 pixels");

    // Mode 2 with camera_to_rec2020_3x3 == nullptr (C++ auto-fitted inverse)
    ff_graph_desc_t t1bMode2Auto = t1bMode2;
    t1bMode2Auto.camera_to_rec2020_3x3 = nullptr;
    check(ff_still_render(stillSess, inSurfRec2020, 0x22345678ULL, &t1bMode2Auto, nullptr, outMode2Auto, nullptr) == FF_OK,
          "Rendered Tier 1B Mode 2 (auto-fitted Rec.2020->Camera matrix)");
    std::vector<float> m2AutoPx(static_cast<size_t>(W) * H * 4u, 0.0f);
    ff_host_buffer_view_t m2AutoView{m2AutoPx.data(), W, H, W * 16u, FF_FMT_RGBA32_FLOAT, 0u};
    check(ff_surface_readback_host(ctx, outMode2Auto, &m2AutoView) == FF_OK, "Downloaded Tier 1B Mode 2 auto-fit output");

    float maxMode1VsAuto = 0.0f;
    for (size_t i = 0; i < static_cast<size_t>(W) * H; ++i) {
        for (int c = 0; c < 3; ++c) {
            maxMode1VsAuto = std::max(maxMode1VsAuto, std::abs(m2AutoPx[i * 4u + c] - t1bPx[i * 4u + c]));
        }
    }
    std::printf("  Tier 1B Mode 2 (auto-fit) vs Mode 1 max RGB diff = %.6f\n", maxMode1VsAuto);
    check(maxMode1VsAuto < 2e-3f, "Tier 1B Mode 2 auto-fit matches Mode 1 to < 2e-3");

    // 6. StreamSession Tier 1B (Mode 1 & Mode 2) + UpstreamExposeLeak Tier 1B
    ff_stream_desc_t stT1B1 = stdesc;
    stT1B1.camera_ssf_3x81           = ssfFlat;
    stT1B1.capture_illuminant_kelvin = 2856.0f;
    stT1B1.input_is_camera_linear    = 1;
    check(ff_stream_prepare(streamSess, W, H, FF_FMT_RGBA32_FLOAT, &stT1B1) == FF_OK,
          "Prepared StreamSession with Tier 1B Mode 1");
    check(ff_stream_render(streamSess, inSurf, &stT1B1, outStreamT1B1, &fres) == FF_OK,
          "Rendered StreamSession with Tier 1B Mode 1");

    std::vector<float> stT1B1Px(static_cast<size_t>(W) * H * 4u, 0.0f);
    ff_host_buffer_view_t stT1B1View{stT1B1Px.data(), W, H, W * 16u, FF_FMT_RGBA32_FLOAT, 0u};
    check(ff_surface_readback_host(ctx, outStreamT1B1, &stT1B1View) == FF_OK, "Downloaded Stream Tier 1B Mode 1 output");

    ff_stream_desc_t stT1B2 = stT1B1;
    stT1B2.input_is_camera_linear = 0;
    stT1B2.camera_to_rec2020_3x3  = mCamToRec.data();
    check(ff_stream_prepare(streamSess, W, H, FF_FMT_RGBA32_FLOAT, &stT1B2) == FF_OK,
          "Prepared StreamSession with Tier 1B Mode 2");
    check(ff_stream_render(streamSess, inSurfRec2020, &stT1B2, outStreamT1B2, &fres) == FF_OK,
          "Rendered StreamSession with Tier 1B Mode 2");

    std::vector<float> stT1B2Px(static_cast<size_t>(W) * H * 4u, 0.0f);
    ff_host_buffer_view_t stT1B2View{stT1B2Px.data(), W, H, W * 16u, FF_FMT_RGBA32_FLOAT, 0u};
    check(ff_surface_readback_host(ctx, outStreamT1B2, &stT1B2View) == FF_OK, "Downloaded Stream Tier 1B Mode 2 output");

    float maxStream1VsStill = 0.0f, maxStream1Vs2 = 0.0f;
    for (size_t i = 0; i < static_cast<size_t>(W) * H; ++i) {
        for (int c = 0; c < 3; ++c) {
            maxStream1VsStill = std::max(maxStream1VsStill, std::abs(stT1B1Px[i * 4u + c] - t1bPx[i * 4u + c]));
            maxStream1Vs2     = std::max(maxStream1Vs2,     std::abs(stT1B2Px[i * 4u + c] - stT1B1Px[i * 4u + c]));
        }
    }
    std::printf("  StreamSession Tier 1B: Mode1 vs Still max=%.6f, Mode2 vs Mode1 max=%.6f\n",
                maxStream1VsStill, maxStream1Vs2);
    check(maxStream1VsStill < 0.015f, "StreamSession Tier 1B Mode 1 matches StillSession (< 0.015 linear)");
    check(maxStream1Vs2 < 2e-3f, "StreamSession Tier 1B Mode 2 matches Stream Mode 1 (< 2e-3 linear)");

    // UpstreamExposeLeak + Tier 1B Mode 2
    ff_light_leak_t leak{};
    leak.frame[0] = 36.0f; leak.frame[1] = 24.0f; leak.frame[2] = 0.0f; leak.frame[3] = 1.53f;
    leak.depths[0] = 0.35f; leak.depths[1] = 0.80f; leak.depths[2] = 1.40f;
    leak.gap[0] = 3.0f; leak.gap[1] = 12.0f; leak.gap[2] = 12.0f; leak.gap[3] = 1.0f;
    leak.mode[0] = 0u; leak.mode[1] = 1u; // back leak, film runs horizontally
    leak.window[0] = 0.0f; leak.window[1] = 0.0f; leak.window[2] = 1.0f; leak.window[3] = 1.0f;
    leak.weights[0] = 1.8f; leak.weights[1] = 0.6f; leak.weights[2] = 0.1f; leak.weights[3] = 0.0f;
    // 16-point quadrature node at 0 with weight 2 so slit integrates cleanly
    leak.legendre[0] = 0.0f; leak.legendre[1] = 2.0f;
    ff_graph_desc_t t1bLeak = t1bMode2;
    t1bLeak.light_leak = &leak;
    check(ff_still_render(stillSess, inSurfRec2020, 0x22345678ULL, &t1bLeak, nullptr, outLeakT1B, nullptr) == FF_OK,
          "Rendered UpstreamExposeLeak + Tier 1B Mode 2 cleanly");
    std::vector<float> leakPx(static_cast<size_t>(W) * H * 4u, 0.0f);
    ff_host_buffer_view_t leakView{leakPx.data(), W, H, W * 16u, FF_FMT_RGBA32_FLOAT, 0u};
    check(ff_surface_readback_host(ctx, outLeakT1B, &leakView) == FF_OK, "Downloaded Tier 1B Light-Leak output");
    bool leakFinite = true;
    float maxLeakDelta = 0.0f;
    for (size_t i = 0; i < static_cast<size_t>(W) * H * 4u; ++i) {
        if (!std::isfinite(leakPx[i]) || leakPx[i] < 0.0f) leakFinite = false;
        if ((i & 3u) != 3u) maxLeakDelta = std::max(maxLeakDelta, std::abs(leakPx[i] - m2Px[i]));
    }
    check(leakFinite && maxLeakDelta > 1e-3f, "UpstreamExposeLeak + Tier 1B Mode 2 is finite and adds light leak");

    ff_surface_destroy(ctx, outLeakT1B);
    ff_surface_destroy(ctx, outStreamT1B2);
    ff_surface_destroy(ctx, outStreamT1B1);
    ff_surface_destroy(ctx, outMode2Auto);
    ff_surface_destroy(ctx, outMode2);
    ff_surface_destroy(ctx, inSurfRec2020);

    ff_session_stream_destroy(streamSess);
    ff_session_still_destroy(stillSess);
    ff_surface_destroy(ctx, outTier1B);
    ff_surface_destroy(ctx, outStream);
    ff_surface_destroy(ctx, outStill);
    ff_surface_destroy(ctx, inSurf);
    ff_context_destroy(ctx);

    if (g_fail > 0) {
        std::fprintf(stderr, "FAILED %d checks.\n", g_fail);
        return 1;
    }
    std::printf("ALL RPR3 Tier 1A & Tier 1B Metal GPU checks PASSED!\n");
    return 0;
}
