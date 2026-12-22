// End-to-end verification suite for RPR3 (Vogel-Bayes) Tier 1A 3D Relative-Ceiling Manifold
// and Tier 1B GPU Sensor-Native Direct Inversion (BayesSolve.slang, BayesExpose.slang) on Apple Metal.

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

bool loadStockSensitivities(const std::string& path, std::array<Spectrum81, 3>& out) {
    std::ifstream ifs(path);
    if (!ifs) return false;
    std::ostringstream ss;
    ss << ifs.rdbuf();
    JsonValue root;
    std::string err;
    if (!JsonValue::parse(ss.str(), root, err)) return false;
    const JsonValue* spectral = root.find("spectral");
    const JsonValue* layers = spectral ? spectral->find("layerSensitivity") : nullptr;
    if (!layers || !layers->isArray() || layers->array().size() < 3) return false;
    for (size_t c = 0; c < 3; ++c) {
        if (layers->array()[c].array().size() < kSpectralBands) return false;
        for (size_t i = 0; i < kSpectralBands; ++i) {
            out[c][i] = static_cast<float>(layers->array()[c].array()[i].number());
        }
    }
    return true;
}

using Operator81 = std::array<std::array<double, kSpectralBands>, 3>;

// Rows that each sum to 1: what a flat, perfectly white surface reads in every channel.
Operator81 whiteBalancedOperator(const std::array<Spectrum81, 3>& response, const Spectrum81& light) {
    Operator81 out{};
    for (size_t c = 0; c < 3; ++c) {
        double sum = 0.0;
        for (size_t i = 0; i < kSpectralBands; ++i) {
            out[c][i] = std::max(static_cast<double>(response[c][i]), 0.0) * static_cast<double>(light[i]);
            sum += out[c][i];
        }
        for (double& v : out[c]) v /= sum;
    }
    return out;
}

// Reference passive peak limit in FP64: the same convex dual the shader solves, by nested golden-section
// search. Slow and derivative-free, so it shares no failure mode with the Newton solve it checks.
double referencePeakLimit(const Operator81& o, const std::array<double, 3>& q) {
    // a = (a_x, a_y, a_z) with dot(a, q) = 1; q's dominant channel is 1, so solve for that component.
    const size_t dom = (q[0] >= q[1] && q[0] >= q[2]) ? 0u : ((q[1] >= q[2]) ? 1u : 2u);
    const size_t s = (dom + 1u) % 3u, t = (dom + 2u) % 3u;
    auto objective = [&](double as, double at) {
        const double ad = 1.0 - as * q[s] - at * q[t];
        double sum = 0.0;
        for (size_t i = 0; i < kSpectralBands; ++i) {
            sum += std::max(ad * o[dom][i] + as * o[s][i] + at * o[t][i], 0.0);
        }
        return sum;
    };
    auto golden = [](auto&& f, double lo, double hi) {
        constexpr double kInvPhi = 0.6180339887498949;
        double x1 = hi - kInvPhi * (hi - lo), x2 = lo + kInvPhi * (hi - lo);
        double f1 = f(x1), f2 = f(x2);
        for (int i = 0; i < 52; ++i) {
            if (f1 <= f2) { hi = x2; x2 = x1; f2 = f1; x1 = hi - kInvPhi * (hi - lo); f1 = f(x1); }
            else          { lo = x1; x1 = x2; f1 = f2; x2 = lo + kInvPhi * (hi - lo); f2 = f(x2); }
        }
        return std::min(f1, f2);
    };
    return golden([&](double as) {
        return golden([&](double at) { return objective(as, at); }, -400.0, 400.0);
    }, -400.0, 400.0);
}

// The exposure a camera-linear colour gets from the table, per unit of its largest channel
// (sampleExposureLUT3D on the CPU).
std::array<double, 3> sampleCameraTable(const std::vector<std::array<float, 4>>& table, uint32_t slices,
                                        const std::array<double, 3>& q, double y, double band) {
    constexpr uint32_t N = SpectralLUTCache::kCameraExposureGridN;
    const size_t face = (q[0] >= q[1] && q[0] >= q[2]) ? 0u : ((q[1] >= q[2]) ? 1u : 2u);
    const double u = q[(face + 1u) % 3u] / q[face] * (N - 1u), v = q[(face + 2u) % 3u] / q[face] * (N - 1u);
    const uint32_t iu = std::min(static_cast<uint32_t>(u), N - 2u), iv = std::min(static_cast<uint32_t>(v), N - 2u);
    auto bilinear = [&](uint32_t slice, size_t ch) {
        auto at = [&](uint32_t dv, uint32_t du) {
            return static_cast<double>(table[((face * slices + slice) * N + iv + dv) * N + iu + du][ch]);
        };
        const double fu = u - iu, fv = v - iv;
        return (at(0, 0) * (1 - fu) + at(0, 1) * fu) * (1 - fv) + (at(1, 0) * (1 - fu) + at(1, 1) * fu) * fv;
    };
    const uint32_t passive = slices - 1u;
    const double ratio = y / bilinear(passive, 3u);
    const double k = std::clamp((ratio - 1.0 + band) / (2.0 * band), 0.0, 1.0);
    const double frac = (ratio >= 1.0 + band) ? 1.0 : ratio - band * k * k;
    const double pos = std::sqrt(std::clamp(frac, 0.0, 1.0)) * (passive - 1u);
    const uint32_t lo = std::min(static_cast<uint32_t>(pos), passive - 2u);
    std::array<double, 3> out{};
    for (size_t c = 0; c < 3; ++c) {
        const double surface = bilinear(lo, c) + (pos - lo) * (bilinear(lo + 1u, c) - bilinear(lo, c));
        out[c] = bilinear(passive, c) + (frac / ratio) * (surface - bilinear(passive, c));
    }
    return out;
}

// The Tier 1B table itself, on six cameras: ceilings no reflectance can exceed, and blue skies that stay
// blue at every brightness.
void checkCameraExposureTables(const char* shaderDir, const std::shared_ptr<ReflectancePriorRPR1>& prior,
                               const std::string& coreDir) {
    std::array<Spectrum81, 3> velvia{};
    check(loadStockSensitivities(coreDir + "/Stocks/velvia50.json", velvia), "Loaded Velvia 50 layer sensitivities");
    auto device = createTestDevice(shaderDir);
    check(device != nullptr, "Created GPU device for the camera exposure tables");
    if (!device) return;
    SpectralLUTCache cache(*device);
    cache.setReflectancePrior(prior);

    constexpr uint32_t N = SpectralLUTCache::kCameraExposureGridN;
    const uint32_t slices = prior->albedoDimension();
    const double ceilingShare = static_cast<double>(prior->generativePrior().passive_ceiling);
    const Operator81 film = whiteBalancedOperator(velvia, illuminantAtLocusNorm(5500.0f));

    for (const char* camera : {"Sony_ILCE-7CM2", "Sony_ILCE-7M4", "Sony_ILCE-7M3", "Canon_EOS_R5",
                               "Fujifilm_X-T4", "Nikon_D850"}) {
        CameraSensorObservation obs;
        obs.active = true;
        obs.input_is_camera_linear = true;
        obs.capture_illum = illuminantAtLocusNorm(6504.0f);
        std::vector<std::array<float, 4>> table;
        const std::string path = coreDir + "/CameraProfiles/" + camera + "_380_780_5.json";
        const bool built = loadCameraProfileJson(path.c_str(), obs.camera_ssf)
            && cache.readCameraExposureTable(velvia, 5500.0f, true, obs, table)
            && table.size() == static_cast<size_t>(3u) * slices * N * N;
        check(built, (std::string(camera) + ": built and read back the Tier 1B exposure table").c_str());
        if (!built) continue;
        const Operator81 cam = whiteBalancedOperator(obs.camera_ssf, obs.capture_illum);
        const auto luma = fitCameraLumaWeights(obs.camera_ssf, obs.capture_illum);

        // The ceiling is passive_ceiling * peak * luminance; recover the peak and hold it to the bound.
        double largestPeak = 0.0, worstError = 0.0;
        bool finite = true;
        for (size_t face = 0; face < 3u; ++face) {
            for (uint32_t v = 0; v < N; ++v) {
                for (uint32_t u = 0; u < N; ++u) {
                    std::array<double, 3> q{};
                    q[face] = 1.0;
                    q[(face + 1u) % 3u] = static_cast<double>(u) / (N - 1u);
                    q[(face + 2u) % 3u] = static_cast<double>(v) / (N - 1u);
                    const double y = q[0] * luma[0] + q[1] * luma[1] + q[2] * luma[2];
                    for (uint32_t s = 0; s < slices; ++s) {
                        for (float e : table[((face * slices + s) * N + v) * N + u]) finite = finite && std::isfinite(e) && e >= 0.0f;
                    }
                    const double peak = table[((face * slices + slices - 1u) * N + v) * N + u][3] / (ceilingShare * y);
                    largestPeak = std::max(largestPeak, peak);
                    if (u % 4u == 0u && v % 4u == 0u) {
                        const double exact = referencePeakLimit(cam, q);
                        if (exact > 2e-2) worstError = std::max(worstError, std::abs(peak - exact) / exact);
                    }
                }
            }
        }
        std::printf("  %s: largest passive peak %.5f, worst error against the FP64 reference %.3f%%\n",
                    camera, largestPeak, 100.0 * worstError);
        check(finite, "Tier 1B table is finite and non-negative");
        check(largestPeak <= 1.0 + 1e-4, "No camera chromaticity gets a passive peak above 1");
        check(worstError < 0.02, "Passive peaks match the FP64 reference (< 2%)");

        // Clear and hazy Rayleigh skies, from deep shade to far above any surface.
        double worstSky = 0.0, reddest = 0.0;
        for (double alpha : {3.6, 4.0}) {
            for (double haze : {0.05, 0.2, 0.6}) {
                std::array<double, 3> q{}, truth{};
                for (size_t i = 0; i < kSpectralBands; ++i) {
                    const double sky = std::pow((380.0 + 5.0 * static_cast<double>(i)) / 550.0, -alpha) + haze;
                    for (size_t c = 0; c < 3; ++c) { q[c] += cam[c][i] * sky; truth[c] += film[c][i] * sky; }
                }
                const double peak = std::max({q[0], q[1], q[2]});
                for (double& v : q) v /= peak;
                for (double y : {0.02, 0.1, 0.2, 0.3, 0.4, 0.5, 0.7, 1.0, 1.5, 3.0, 8.0}) {
                    const auto e = sampleCameraTable(table, slices, q, y, 0.16);
                    worstSky = std::max(worstSky, std::abs(std::log2((e[0] / e[1]) / (truth[0] / truth[1]))));
                    reddest = std::max(reddest, e[0] / e[1]);
                }
            }
        }
        std::printf("  %s: blue sky on Velvia 50, worst red/green error %.2f stops, reddest E_R/E_G %.3f\n",
                    camera, worstSky, reddest);
        check(reddest < 1.0, "Blue sky exposes red below green at every brightness");
        check(worstSky < 0.5, "Blue sky red/green balance is within half a stop of the real spectrum");
    }

    // A film exposed from the solve kept for another film gets the table it gets from its own.
    std::array<Spectrum81, 3> provia{};
    CameraSensorObservation obs;
    obs.active = true;
    obs.input_is_camera_linear = true;
    obs.capture_illum = illuminantAtLocusNorm(5000.0f);
    std::vector<std::array<float, 4>> other, kept, fresh;
    check(loadStockSensitivities(coreDir + "/Stocks/provia100f.json", provia)
              && loadCameraProfileJson((coreDir + "/CameraProfiles/Nikon_D850_380_780_5.json").c_str(), obs.camera_ssf)
              && cache.readCameraExposureTable(velvia, 5500.0f, true, obs, other)
              && cache.readCameraExposureTable(provia, 5500.0f, true, obs, kept),
          "Built a second film's table from the kept camera solve");
    cache.releaseCameraSolve();
    check(cache.readCameraExposureTable(provia, 5500.0f, true, obs, fresh), "Built the same table from a new solve");
    check(!kept.empty() && kept == fresh && kept != other, "The kept solve gives each film its own exact table");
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

    const std::string camDir = std::string(camPath).substr(0, std::string(camPath).find_last_of("/\\"));
    checkCameraExposureTables(shaderDir, prior, camDir + "/..");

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
    // The two modes reach the table with inputs that differ by float rounding. The sampler's filter weights
    // have 8 bits, so an input on the edge of one moves the output by a whole weight step, up to 2.3e-3 here.
    check(maxStream1Vs2 < 4e-3f, "StreamSession Tier 1B Mode 2 matches Stream Mode 1 (< 4e-3 linear)");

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

    // 7. Highlights and Shadows scale a colour's exposure without changing its spectrum: the same render
    // comes from the exposure control set to the same number of stops.
    {
        const std::array<std::array<float, 3>, 4> patches = {{
            {0.62f, 0.84f, 1.20f},   // Sky brighter than a surface of its colour can be
            {0.012f, 0.018f, 0.030f}, // The same blue in deep shade
            {0.90f, 0.35f, 0.10f},   // Bright orange
            {0.030f, 0.003f, 0.002f}, // Red in deep shade
        }};
        for (int stream = 0; stream < 2; ++stream) {
            float worst = 0.0f;
            bool rendered = true;
            for (const auto& rgb : patches) {
                std::vector<float> flat(static_cast<size_t>(W) * H * 4u, 1.0f);
                for (size_t i = 0; i < static_cast<size_t>(W) * H; ++i) {
                    for (size_t c = 0; c < 3; ++c) flat[i * 4u + c] = rgb[c];
                }
                ff_surface_t patch = nullptr;
                ff_host_buffer_view_t view{flat.data(), W, H, W * 16u, FF_FMT_RGBA32_FLOAT, 0u};
                rendered = rendered && ff_surface_upload_host(ctx, &view, &patch) == FF_OK;
                const float luminance = 0.2627002120f * rgb[0] + 0.6779980715f * rgb[1] + 0.0593017165f * rgb[2];
                // Highlights meter by luminance; Shadows by its geometric mean with the strongest channel.
                const float peak  = std::max({rgb[0], rgb[1], rgb[2]});
                const float stops = std::log2((luminance > 0.18f ? luminance : std::sqrt(luminance * peak)) / 0.18f);
                const float amount = stops > 0.0f ? -0.7f : 0.7f;
                const float x = std::min(std::abs(stops) / 6.0f, 1.0f);
                const float toneEv = 3.0f * amount * x * x * (3.0f - 2.0f * x);
                std::array<std::array<float, 4>, 2> centre{};
                for (int viaExposure = 0; viaExposure < 2; ++viaExposure) {
                    std::vector<float> px(static_cast<size_t>(W) * H * 4u, 0.0f);
                    ff_host_buffer_view_t out{px.data(), W, H, W * 16u, FF_FMT_RGBA32_FLOAT, 0u};
                    auto set = [&](auto& d) {
                        d.exposure_ev      = viaExposure ? toneEv : 0.0f;
                        d.scene_highlights = (!viaExposure && stops > 0.0f) ? amount : 0.0f;
                        d.scene_shadows    = (!viaExposure && stops < 0.0f) ? amount : 0.0f;
                    };
                    if (stream) {
                        ff_stream_desc_t d = stdesc;
                        set(d);
                        rendered = rendered && ff_stream_prepare(streamSess, W, H, FF_FMT_RGBA32_FLOAT, &d) == FF_OK
                            && ff_stream_render(streamSess, patch, &d, outStream, &fres) == FF_OK;
                    } else {
                        ff_graph_desc_t d = gdesc;
                        set(d);
                        const uint64_t id = 0x33000000ULL + static_cast<uint64_t>(rgb[2] * 1000.0f);
                        rendered = rendered && ff_still_render(stillSess, patch, id, &d, nullptr, outStream, nullptr) == FF_OK;
                    }
                    rendered = rendered && ff_surface_readback_host(ctx, outStream, &out) == FF_OK;
                    std::copy_n(px.begin() + static_cast<std::ptrdiff_t>((32u * W + 32u) * 4u), 4, centre[static_cast<size_t>(viaExposure)].begin());
                }
                for (size_t c = 0; c < 3; ++c) worst = std::max(worst, std::abs(centre[0][c] - centre[1][c]));
                ff_surface_destroy(ctx, patch);
            }
            std::printf("  Highlights/Shadows vs exposure (%s): max RGB diff = %.6f\n", stream ? "stream" : "still", worst);
            check(rendered, "Rendered Highlights/Shadows patches");
            check(worst < 2e-3f, "Highlights and Shadows keep a colour's spectrum (< 2e-3 linear)");
        }
    }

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
