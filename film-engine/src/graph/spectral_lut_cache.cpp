#include "film/graph/spectral_lut_cache.hpp"
#include "film/assets/status_unmix.hpp"
#include "film/graph/gpu_params.hpp"

#include <algorithm>
#include <cmath>
#include <cstring>
#if defined(__APPLE__)
#include <dispatch/dispatch.h>
#elif !defined(__EMSCRIPTEN__)
#include <thread>
#endif

namespace film::graph {

namespace {

template <typename Fn>
void parallelForIndex(size_t count, Fn&& fn) {
    if (count == 0) return;
#if defined(__APPLE__)
    if (count == 1) { fn(0); return; }
    struct Ctx { Fn* f; };
    Ctx ctx{&fn};
    dispatch_apply_f(count, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), &ctx,
                     [](void* p, size_t i) { (*static_cast<Ctx*>(p)->f)(i); });
#elif !defined(__EMSCRIPTEN__)
    const unsigned hw = std::max(1u, std::thread::hardware_concurrency());
    const size_t numThreads = std::min<size_t>(count, hw);
    if (numThreads <= 1) {
        for (size_t i = 0; i < count; ++i) fn(i);
        return;
    }
    std::vector<std::thread> workers;
    workers.reserve(numThreads - 1);
    const size_t chunk = (count + numThreads - 1) / numThreads;
    for (size_t t = 1; t < numThreads; ++t) {
        const size_t beg = t * chunk;
        const size_t end = std::min(count, beg + chunk);
        if (beg < end) {
            workers.emplace_back([beg, end, &fn]() {
                for (size_t i = beg; i < end; ++i) fn(i);
            });
        }
    }
    const size_t end0 = std::min(count, chunk);
    for (size_t i = 0; i < end0; ++i) fn(i);
    for (auto& w : workers) w.join();
#else
    for (size_t i = 0; i < count; ++i) fn(i);
#endif
}

using namespace film::core;
using namespace film::assets;
using namespace film::compute;

constexpr double kLn10 = 2.30258509299404568402;

struct alignas(16) ExposureBuildParamsGPU {
    uint32_t grid_n       = 97;
    uint32_t hull_count   = 0;
    float    locus_margin = 0.995f;
    float    pad0         = 0.0f;
    Float4   white_xyz{};
    Float4   ref_denom{};
    Float4   cmf_prior[81]{};
    Float4   film_sens[81]{};
    Float4   hull_edges[48]{};
};

struct alignas(16) FilmToReceiverBuildParamsGPU {
    uint32_t lut_dim       = 33;
    uint32_t is_monochrome = 0;
    float    callier_blend = 0.0f;
    float    pad0          = 0.0f;
    Float4   d_max{};
    Float4   callier_q{};
    Float4   timing_offset{};
    Float4   base_and_lamp[81]{};
    Float4   unit_dyes[81]{};
    Float4   recv_sens[81]{};
};

struct alignas(16) PrintToXYZBuildParamsGPU {
    uint32_t lut_dim       = 33;
    uint32_t is_monochrome = 0;
    uint32_t adapt_to_d65  = 1;
    float    callier_blend = 0.0f;
    Float4   d_max{};
    Float4   callier_q{};
    Float4   norm_and_flare{};
    Float4   bradford_row0{};
    Float4   bradford_row1{};
    Float4   bradford_row2{};
    Float4   base_and_lamp[81]{};
    Float4   unit_dyes[81]{};
    Float4   cie_cmf[81]{};
};

uint64_t fnv1a(const void* data, size_t n, uint64_t h = 14695981039346656037ull) noexcept {
    const auto* p = static_cast<const uint8_t*>(data);
    for (size_t i = 0; i < n; ++i) {
        h ^= p[i];
        h *= 1099511628211ull;
    }
    return h;
}

template <typename T>
uint64_t hashPod(const T& v, uint64_t h) noexcept {
    return fnv1a(&v, sizeof(T), h);
}

// Compute 3x3 Bradford chromatic adaptation matrix from srcWhite -> dstWhite
void computeBradfordMatrix(const std::array<double, 3>& srcW,
                           const std::array<double, 3>& dstW,
                           Float4& r0, Float4& r1, Float4& r2) noexcept
{
    auto col0 = bradfordAdaptXYZ({1.0, 0.0, 0.0}, srcW, dstW);
    auto col1 = bradfordAdaptXYZ({0.0, 1.0, 0.0}, srcW, dstW);
    auto col2 = bradfordAdaptXYZ({0.0, 0.0, 1.0}, srcW, dstW);
    r0 = {static_cast<float>(col0[0]), static_cast<float>(col1[0]), static_cast<float>(col2[0]), 0.0f};
    r1 = {static_cast<float>(col0[1]), static_cast<float>(col1[1]), static_cast<float>(col2[1]), 0.0f};
    r2 = {static_cast<float>(col0[2]), static_cast<float>(col1[2]), static_cast<float>(col2[2]), 0.0f};
}

} // namespace

SpectralLUTCache::SpectralLUTCache(IGpuDevice& device, size_t max_entries)
    : device_(device), max_entries_(std::max<size_t>(max_entries, 4)) {}

SpectralLUTCache::~SpectralLUTCache() {
    clear();
}

bool SpectralLUTCache::initPipelines(bool fail_on_archive_miss) {
    pso_exposure_     = device_.createComputePipeline("build_exposure_lut",         "buildExposureLUT",        fail_on_archive_miss);
    pso_film_to_recv_ = device_.createComputePipeline("build_film_to_receiver_lut", "buildFilmToReceiverLUT",  fail_on_archive_miss);
    pso_print_to_xyz_ = device_.createComputePipeline("build_print_to_xyz_lut",     "buildPrintToXYZLUT",      fail_on_archive_miss);
    return pso_exposure_.valid() && pso_film_to_recv_.valid() && pso_print_to_xyz_.valid();
}

void SpectralLUTCache::clear() {
    for (const auto& e : lru_) device_.destroyTexture(e.tex);
    lru_.clear();
    map_.clear();
}

void SpectralLUTCache::pin(GpuTextureHandle tex) noexcept {
    if (!tex.valid()) return;
    for (auto& e : lru_) {
        if (e.tex == tex) {
            ++e.pin_count;
            return;
        }
    }
}

void SpectralLUTCache::unpin(GpuTextureHandle tex) noexcept {
    if (!tex.valid()) return;
    for (auto& e : lru_) {
        if (e.tex == tex) {
            if (e.pin_count > 0) --e.pin_count;
            break;
        }
    }
    evictIfNeeded();
}

void SpectralLUTCache::evictIfNeeded(bool protect_front) {
    while (lru_.size() > max_entries_) {
        // Evict oldest UNPINNED entry from back; never destroy a pinned LUT or a brand-new
        // entry at lru_.begin() before its caller has had a chance to pin it!
        auto stop = (protect_front && !lru_.empty()) ? std::next(lru_.begin()) : lru_.begin();
        auto it = lru_.end();
        while (it != stop) {
            --it;
            if (it->pin_count == 0) {
                map_.erase(it->key);
                device_.destroyTexture(it->tex);
                lru_.erase(it);
                goto next_check;
            }
        }
        break; // All eligible cached entries are actively pinned (or protected front)
    next_check:;
    }
}

GpuTextureHandle SpectralLUTCache::lookupLru(uint64_t key) {
    auto it = map_.find(key);
    if (it == map_.end()) return {};
    lru_.splice(lru_.begin(), lru_, it->second);
    ++hits_;
    return it->second->tex;
}

void SpectralLUTCache::insertLru(uint64_t key, GpuTextureHandle tex) {
    lru_.push_front({key, tex, 0u});
    map_[key] = lru_.begin();
    ++misses_;
    evictIfNeeded(true);
}

GpuTextureHandle SpectralLUTCache::getOrBuildExposureLUT(const ResolvedFilmStock& stock,
                                                         bool match_working_white_balance,
                                                         DispatchStats* out_build_stats)
{
    if (reflectance_prior_) {
        uint64_t key = 0xE1000002ull;
        key = hashPod(reflectance_prior_->contentHash(), key);
        key = hashPod(stock.spectral_sensitivities, key);
        key = hashPod(match_working_white_balance, key);
        key = hashPod(stock.reference_illuminant_kelvin, key);

        if (auto cached = lookupLru(key); cached.valid()) return cached;

        constexpr uint32_t kGridN = 33;
        const float invN1 = 1.0f / static_cast<float>(kGridN - 1u);
        const float margin = 1.5f * invN1;
        const Spectrum81 refIll   = illuminantAtLocusNorm(stock.reference_illuminant_kelvin);
        const Spectrum81 sceneIll = match_working_white_balance ? refIll : illuminantD65Norm();

        std::vector<Float4> table(static_cast<size_t>(3u) * kGridN * kGridN);
        reflectance_prior_->evalDomainExposureTable(kGridN, stock.spectral_sensitivities,
                                                    sceneIll, refIll, margin,
                                                    reinterpret_cast<float*>(table.data()));

        const uint64_t lutBytes = static_cast<uint64_t>(table.size()) * sizeof(Float4);
        TextureDesc td{};
        td.width  = kGridN;
        td.height = kGridN;
        td.depth  = 3;
        td.dim    = TextureDim::Tex3D;
        td.format = PixelFormat::RGBA32Float;
        td.usage  = TextureUsage::Sampled | TextureUsage::CopyDst;
        td.debug_label = "ExposureLUT_RPR1_3x33x33";
        auto tex = device_.createTexture(td);
        if (!tex.valid()) return {};

        auto stageBuf = device_.createBuffer({lutBytes, BufferUsage::CopySrc | BufferUsage::CopyDst, "ExposureRPR1Stage"});
        bool ok = false;
        if (stageBuf.valid()) {
            device_.uploadBuffer(stageBuf, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(table.data()), lutBytes));
            ok = device_.submitAndWait([&](IGpuCommandEncoder& enc) {
                enc.copyBufferToTexture3D(stageBuf, 0, kGridN * sizeof(Float4), kGridN * kGridN * sizeof(Float4),
                                          tex, kGridN, kGridN, 3);
            }, out_build_stats);
            device_.destroyBuffer(stageBuf);
        }
        if (!ok) {
            device_.destroyTexture(tex);
            return {};
        }
        insertLru(key, tex);
        return tex;
    }

    uint64_t key = 0xE1000001ull;
    key = hashPod(stock.spectral_sensitivities, key);
    key = hashPod(match_working_white_balance, key);
    if (!match_working_white_balance) key = hashPod(stock.reference_illuminant_kelvin, key);

    if (auto cached = lookupLru(key); cached.valid()) return cached;
    if (!pso_exposure_.valid() && !initPipelines(false)) return {};

    constexpr uint32_t kGridN = 97;
    const auto& xBar = cieXBar();
    const auto& yBar = cieYBar();
    const auto& zBar = cieZBar();
    const auto& d65  = illuminantD65Norm();
    Spectrum81 refIll = match_working_white_balance
        ? d65
        : planckianIlluminantNorm(stock.reference_illuminant_kelvin);

    ExposureBuildParamsGPU params{};
    params.grid_n       = kGridN;
    params.locus_margin = 0.995f;
    auto wp = whitePointD65XYZ();
    params.white_xyz = {
        static_cast<float>(wp[0]), static_cast<float>(wp[1]), static_cast<float>(wp[2]),
        static_cast<float>(wp[0] + wp[1] + wp[2])
    };

    double refD[3] = {0.0, 0.0, 0.0};
    for (size_t i = 0; i < kSpectralBands; ++i) {
        double s = static_cast<double>(xBar[i]) + static_cast<double>(yBar[i]) + static_cast<double>(zBar[i]);
        bool valid = (s > 1e-9 && d65[i] > 1e-12f);
        if (valid) {
            params.cmf_prior[i] = {
                static_cast<float>(static_cast<double>(xBar[i]) / s),
                static_cast<float>(static_cast<double>(yBar[i]) / s),
                static_cast<float>(static_cast<double>(d65[i]) * s),
                d65[i]
            };
        }
        params.film_sens[i] = {
            stock.spectral_sensitivities[0][i],
            stock.spectral_sensitivities[1][i],
            stock.spectral_sensitivities[2][i],
            0.0f
        };
        for (int c = 0; c < 3; ++c) {
            refD[c] += static_cast<double>(refIll[i]) * static_cast<double>(stock.spectral_sensitivities[c][i]);
        }
    }
    params.ref_denom = {static_cast<float>(refD[0]), static_cast<float>(refD[1]), static_cast<float>(refD[2]), 0.0f};

    auto edges = spectralLocusHullEdges();
    params.hull_count = static_cast<uint32_t>(std::min<size_t>(edges.size(), 48));
    for (uint32_t e = 0; e < params.hull_count; ++e) {
        params.hull_edges[e] = {edges[e].ax, edges[e].ay, edges[e].nx_out, edges[e].ny_out};
    }

    auto ubo = device_.createBuffer({sizeof(params), BufferUsage::Uniform | BufferUsage::CopyDst, "ExposureBuildUBO"});
    uint64_t lutBytes = static_cast<uint64_t>(kGridN) * kGridN * 3 * sizeof(Float4);
    auto outBuf = device_.createBuffer({lutBytes, BufferUsage::Storage | BufferUsage::CopySrc, "ExposureLutStage"});
    device_.uploadBuffer(ubo, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(&params), sizeof(params)));

    TextureDesc td{};
    td.width  = kGridN;
    td.height = kGridN;
    td.depth  = 3;
    td.dim    = TextureDim::Tex3D;
    td.format = PixelFormat::RGBA32Float;
    td.usage  = TextureUsage::Sampled | TextureUsage::CopyDst;
    td.debug_label = "ExposureLUT_3x97x97";
    auto tex = device_.createTexture(td);

    BufferBinding bufs[2] = {{ubo, 0}, {outBuf, 0}};
    BindGroup bg{bufs, {}, {}};
    bool ok = device_.submitAndWait([&](IGpuCommandEncoder& enc) {
        enc.dispatchCompute(pso_exposure_, bg, kGridN, kGridN, 3, 8, 8, 1);
        enc.copyBufferToTexture3D(outBuf, 0, kGridN * sizeof(Float4), kGridN * kGridN * sizeof(Float4),
                                  tex, kGridN, kGridN, 3);
    }, out_build_stats);

    device_.destroyBuffer(ubo);
    device_.destroyBuffer(outBuf);
    if (!ok) {
        device_.destroyTexture(tex);
        return {};
    }
    insertLru(key, tex);
    return tex;
}

GpuTextureHandle SpectralLUTCache::getOrBuildFilmToReceiverLUT(const FilmMaterial& mat,
                                                               const std::array<Spectrum81, 3>& recv_sens,
                                                               const Spectrum81& lamp,
                                                               const std::array<float, 3>& timing_offset,
                                                               float callier_blend,
                                                               DispatchStats* out_build_stats)
{
    uint64_t key = 0xF2000002ull;
    key = hashPod(mat.content_hash, key);
    key = hashPod(mat.layout, key);
    key = hashPod(recv_sens, key);
    key = hashPod(lamp, key);
    key = hashPod(timing_offset, key);
    key = hashPod(callier_blend, key);

    if (auto cached = lookupLru(key); cached.valid()) return cached;
    if (!pso_film_to_recv_.valid() && !initPipelines(false)) return {};

    constexpr uint32_t kDim = 33;
    FilmToReceiverBuildParamsGPU params{};
    params.lut_dim       = kDim;
    params.is_monochrome = (mat.layout == DensityLayout::MonoSilver) ? 1u : 0u;
    params.callier_blend = callier_blend;
    params.d_max         = {mat.nominal_dmax[0], mat.nominal_dmax[1], mat.nominal_dmax[2], 0.0f};
    params.callier_q     = {mat.callier_q[0], mat.callier_q[1], mat.callier_q[2], mat.callier_q[3]};
    params.timing_offset = {timing_offset[0], timing_offset[1], timing_offset[2], 0.0f};
    for (size_t w = 0; w < kSpectralBands; ++w) {
        params.base_and_lamp[w] = {mat.base_mask_spectrum[w], lamp[w], mat.unit_dyes[3][w], 0.0f};
        params.unit_dyes[w]     = {mat.unit_dyes[0][w], mat.unit_dyes[1][w], mat.unit_dyes[2][w], 0.0f};
        params.recv_sens[w]     = {recv_sens[0][w], recv_sens[1][w], recv_sens[2][w], 0.0f};
    }

    auto ubo = device_.createBuffer({sizeof(params), BufferUsage::Uniform | BufferUsage::CopyDst, "FilmToRecvBuildUBO"});
    uint64_t lutBytes = static_cast<uint64_t>(kDim) * kDim * kDim * sizeof(Float4);
    auto outBuf = device_.createBuffer({lutBytes, BufferUsage::Storage | BufferUsage::CopySrc, "FilmToRecvStage"});
    device_.uploadBuffer(ubo, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(&params), sizeof(params)));

    TextureDesc td{};
    td.width = kDim; td.height = kDim; td.depth = kDim;
    td.dim    = TextureDim::Tex3D;
    td.format = PixelFormat::RGBA32Float;
    td.usage  = TextureUsage::Sampled | TextureUsage::CopyDst;
    td.debug_label = "FilmToReceiverLUT_33";
    auto tex = device_.createTexture(td);

    BufferBinding bufs[2] = {{ubo, 0}, {outBuf, 0}};
    BindGroup bg{bufs, {}, {}};
    bool ok = device_.submitAndWait([&](IGpuCommandEncoder& enc) {
        enc.dispatchCompute(pso_film_to_recv_, bg, kDim, kDim, kDim, 4, 4, 4);
        enc.copyBufferToTexture3D(outBuf, 0, kDim * sizeof(Float4), kDim * kDim * sizeof(Float4),
                                  tex, kDim, kDim, kDim);
    }, out_build_stats);

    device_.destroyBuffer(ubo);
    device_.destroyBuffer(outBuf);
    if (!ok) {
        device_.destroyTexture(tex);
        return {};
    }
    insertLru(key, tex);
    return tex;
}

GpuTextureHandle SpectralLUTCache::getOrBuildDigitalReferenceLUT(const FilmMaterial& mat,
                                                                 const ResolvedFilmStock* opt_stock,
                                                                 const std::array<Spectrum81, 3>& paper_sens,
                                                                 float callier_blend,
                                                                 bool apply_toe_balance,
                                                                 DispatchStats* out_build_stats)
{
    const bool useToe = apply_toe_balance && (opt_stock != nullptr) && !opt_stock->hd_curves[0].log_h.empty()
                        && (mat.layout != DensityLayout::MonoSilver);

    uint64_t key = 0xF2000009ull;
    key = hashPod(mat.content_hash, key);
    key = hashPod(mat.layout, key);
    key = hashPod(paper_sens, key);
    key = hashPod(callier_blend, key);
    key = hashPod(useToe, key);
    if (useToe) {
        for (int c = 0; c < 3; ++c) {
            key = fnv1a(opt_stock->hd_curves[c].log_h.data(),
                        opt_stock->hd_curves[c].log_h.size() * sizeof(float), key);
            key = fnv1a(opt_stock->hd_curves[c].density.data(),
                        opt_stock->hd_curves[c].density.size() * sizeof(float), key);
        }
    }

    if (auto cached = lookupLru(key); cached.valid()) return cached;

    constexpr uint32_t kDim = 33;
    const double q0 = 1.0 + std::clamp(static_cast<double>(callier_blend), 0.0, 1.0) * (mat.callier_q[0] - 1.0);
    const double q1 = 1.0 + std::clamp(static_cast<double>(callier_blend), 0.0, 1.0) * (mat.callier_q[1] - 1.0);
    const double q2 = 1.0 + std::clamp(static_cast<double>(callier_blend), 0.0, 1.0) * (mat.callier_q[2] - 1.0);

    auto evalEnergy = [&](double d0, double d1, double d2) -> std::array<double, 3> {
        std::array<double, 3> e{0.0, 0.0, 0.0};
        for (size_t w = 0; w < kSpectralBands; ++w) {
            const double D = static_cast<double>(mat.base_mask_spectrum[w])
                           + q0 * d0 * static_cast<double>(mat.unit_dyes[0][w])
                           + q1 * d1 * static_cast<double>(mat.unit_dyes[1][w])
                           + q2 * d2 * static_cast<double>(mat.unit_dyes[2][w]);
            const double t = std::exp(-D * kLn10);
            e[0] += t * static_cast<double>(paper_sens[0][w]);
            e[1] += t * static_cast<double>(paper_sens[1][w]);
            e[2] += t * static_cast<double>(paper_sens[2][w]);
        }
        return e;
    };

    const auto midE = evalEnergy(mat.nominal_midgrey_d[0], mat.nominal_midgrey_d[1], mat.nominal_midgrey_d[2]);
    DigitalReferenceUnmixer unmixer(paper_sens);

    auto readUnmixed = [&](double d0, double d1, double d2) -> std::array<float, 3> {
        const auto e = evalEnergy(d0, d1, d2);
        std::array<float, 3> rel = {
            static_cast<float>(std::log10(std::max(e[0], 1e-12) / std::max(midE[0], 1e-12))),
            static_cast<float>(std::log10(std::max(e[1], 1e-12) / std::max(midE[1], 1e-12))),
            static_cast<float>(std::log10(std::max(e[2], 1e-12) / std::max(midE[2], 1e-12)))
        };
        return unmixer.read(rel);
    };

    // Optional Auto Levels per-channel shadow toe balance (ScreenToeBalance from SpectralModel.swift)
    std::array<std::vector<std::pair<float, float>>, 3> toeWedges;
    if (useToe) {
        std::array<float, 3> dMin = {
            opt_stock->hd_curves[0].evaluate(-8.0f),
            opt_stock->hd_curves[1].evaluate(-8.0f),
            opt_stock->hd_curves[2].evaluate(-8.0f)
        };
        for (int i = 0; i <= 256; ++i) {
            const float logH = -8.0f * (static_cast<float>(i) / 256.0f);
            const double d0 = std::max(static_cast<double>(opt_stock->hd_curves[0].evaluate(logH)) - static_cast<double>(dMin[0]), 0.0);
            const double d1 = std::max(static_cast<double>(opt_stock->hd_curves[1].evaluate(logH)) - static_cast<double>(dMin[1]), 0.0);
            const double d2 = std::max(static_cast<double>(opt_stock->hd_curves[2].evaluate(logH)) - static_cast<double>(dMin[2]), 0.0);
            const auto r = readUnmixed(d0, d1, d2);
            for (int c = 0; c < 3; ++c) {
                if (toeWedges[c].empty() || r[c] > toeWedges[c].back().first + 1e-5f) {
                    toeWedges[c].emplace_back(r[c], r[1] - r[c]);
                }
            }
        }
    }

    auto applyToe = [&](std::array<float, 3> r) -> std::array<float, 3> {
        if (!useToe) return r;
        for (int c = 0; c < 3; ++c) {
            const auto& samples = toeWedges[c];
            if (samples.size() < 2) continue;
            const auto& first = samples.front();
            const auto& last  = samples.back();
            if (last.first <= first.first) continue;
            const float from = first.first + 0.5f * (last.first - first.first);
            const float v = r[c];
            if (v <= from) continue;
            float offset = last.second;
            for (size_t idx = 1; idx < samples.size(); ++idx) {
                if (samples[idx].first >= v) {
                    const auto& a = samples[idx - 1];
                    const auto& b = samples[idx];
                    offset = a.second + (b.second - a.second) * (v - a.first) / std::max(b.first - a.first, 1e-6f);
                    break;
                }
            }
            const float t = std::min((v - from) / std::max(last.first - from, 1e-6f), 1.0f);
            r[c] = v + t * t * (3.0f - 2.0f * t) * (offset - first.second);
        }
        return r;
    };

    const double invN1 = 1.0 / static_cast<double>(kDim - 1u);
    const double invMidE[3] = {
        1.0 / std::max(midE[0], 1e-12),
        1.0 / std::max(midE[1], 1e-12),
        1.0 / std::max(midE[2], 1e-12)
    };
    const double delta0 = invN1 * static_cast<double>(mat.nominal_dmax[0]);
    std::array<double, kSpectralBands> baseW0{}, baseW1{}, baseW2{}, step0{};
    std::array<uint8_t, kSpectralBands> activeW{};
    size_t activeWCount = 0;
    for (size_t w = 0; w < kSpectralBands; ++w) {
        const double bt = std::exp(-static_cast<double>(mat.base_mask_spectrum[w]) * kLn10);
        baseW0[w] = bt * static_cast<double>(paper_sens[0][w]);
        baseW1[w] = bt * static_cast<double>(paper_sens[1][w]);
        baseW2[w] = bt * static_cast<double>(paper_sens[2][w]);
        step0[w]  = std::exp(-q0 * delta0 * static_cast<double>(mat.unit_dyes[0][w]) * kLn10);
        if (baseW0[w] > 0.0 || baseW1[w] > 0.0 || baseW2[w] > 0.0) {
            activeW[activeWCount++] = static_cast<uint8_t>(w);
        }
    }

    std::vector<Float4> table(static_cast<size_t>(kDim) * kDim * kDim);
    parallelForIndex(kDim, [&](size_t zIdx) {
        const uint32_t z = static_cast<uint32_t>(zIdx);
        const double d2 = (static_cast<double>(z) * invN1) * static_cast<double>(mat.nominal_dmax[2]);
        std::array<double, kSpectralBands> tZ{};
        for (size_t ak = 0; ak < activeWCount; ++ak) {
            const size_t w = activeW[ak];
            tZ[ak] = std::exp(-q2 * d2 * static_cast<double>(mat.unit_dyes[2][w]) * kLn10);
        }
        std::array<double, kSpectralBands> tCur{};
        for (uint32_t y = 0; y < kDim; ++y) {
            const double d1 = (static_cast<double>(y) * invN1) * static_cast<double>(mat.nominal_dmax[1]);
            for (size_t ak = 0; ak < activeWCount; ++ak) {
                const size_t w = activeW[ak];
                tCur[ak] = tZ[ak] * std::exp(-q1 * d1 * static_cast<double>(mat.unit_dyes[1][w]) * kLn10);
            }
            for (uint32_t x = 0; x < kDim; ++x) {
                double e0 = 0.0, e1 = 0.0, e2 = 0.0;
                for (size_t ak = 0; ak < activeWCount; ++ak) {
                    const size_t w = activeW[ak];
                    const double t = tCur[ak];
                    e0 += t * baseW0[w];
                    e1 += t * baseW1[w];
                    e2 += t * baseW2[w];
                    tCur[ak] = t * step0[w];
                }
                const std::array<float, 3> rel = {
                    static_cast<float>(std::log10(std::max(e0, 1e-12) * invMidE[0])),
                    static_cast<float>(std::log10(std::max(e1, 1e-12) * invMidE[1])),
                    static_cast<float>(std::log10(std::max(e2, 1e-12) * invMidE[2]))
                };
                const auto u = applyToe(unmixer.read(rel, 2e-6f));
                const size_t idx = (static_cast<size_t>(z) * kDim + y) * kDim + x;
                table[idx] = {u[0], u[1], u[2], 0.0f};
            }
        }
    });

    const uint64_t lutBytes = static_cast<uint64_t>(table.size()) * sizeof(Float4);
    TextureDesc td{};
    td.width = kDim; td.height = kDim; td.depth = kDim;
    td.dim    = TextureDim::Tex3D;
    td.format = PixelFormat::RGBA32Float;
    td.usage  = TextureUsage::Sampled | TextureUsage::CopyDst;
    td.debug_label = "DigitalReferenceLUT_33";
    auto tex = device_.createTexture(td);
    if (!tex.valid()) return {};

    auto stageBuf = device_.createBuffer({lutBytes, BufferUsage::CopySrc | BufferUsage::CopyDst, "DigitalRefStage"});
    bool ok = false;
    if (stageBuf.valid()) {
        device_.uploadBuffer(stageBuf, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(table.data()), lutBytes));
        ok = device_.submitAndWait([&](IGpuCommandEncoder& enc) {
            enc.copyBufferToTexture3D(stageBuf, 0, kDim * sizeof(Float4), kDim * kDim * sizeof(Float4),
                                      tex, kDim, kDim, kDim);
        }, out_build_stats);
        device_.destroyBuffer(stageBuf);
    }
    if (!ok) {
        device_.destroyTexture(tex);
        return {};
    }
    insertLru(key, tex);
    return tex;
}

GpuTextureHandle SpectralLUTCache::getOrBuildPrintToXYZLUT(const FilmMaterial& mat,
                                                           const Spectrum81& viewing_lamp,
                                                           bool normalize_to_clear_base,
                                                           bool adapt_to_d65,
                                                           float callier_blend,
                                                           DispatchStats* out_build_stats,
                                                           bool adapt_to_lad_white,
                                                           bool unmix_status_a_3d,
                                                           bool adapt_to_midgrey_18pct)
{
    uint64_t key = 0xD3000003ull;
    key = hashPod(mat.content_hash, key);
    key = hashPod(mat.layout, key);
    key = hashPod(viewing_lamp, key);
    key = hashPod(normalize_to_clear_base, key);
    key = hashPod(adapt_to_d65, key);
    key = hashPod(callier_blend, key);
    key = hashPod(adapt_to_lad_white, key);
    key = hashPod(unmix_status_a_3d, key);
    if (adapt_to_midgrey_18pct) key = hashPod(adapt_to_midgrey_18pct, key);

    if (auto cached = lookupLru(key); cached.valid()) return cached;
    if (!unmix_status_a_3d && !pso_print_to_xyz_.valid() && !initPipelines(false)) return {};

    constexpr uint32_t kDim = 33;
    const auto& xBar = cieXBar();
    const auto& yBar = cieYBar();
    const auto& zBar = cieZBar();

    double normScale = 1.0;
    std::array<double, 3> srcW = whitePointD65XYZ();

    if (adapt_to_lad_white || adapt_to_midgrey_18pct) {
        std::optional<BaseAwareDyeUnmixer> statusAUnmixer;
        if (unmix_status_a_3d && mat.layout != DensityLayout::MonoSilver) {
            std::array<Spectrum81, 3> dyes = {mat.unit_dyes[0], mat.unit_dyes[1], mat.unit_dyes[2]};
            statusAUnmixer.emplace(BaseAwareDyeUnmixer::forBasis(dyes, mat.base_mask_spectrum, IntegralBasis::StatusA));
        }
        auto evalRawXYZ = [&](const std::array<float, 3>& dIn) {
            std::array<double, 3> d = {dIn[0], dIn[1], dIn[2]};
            if (statusAUnmixer) {
                d = statusAUnmixer->unmixNetDensity(d, false).analytical_net_d;
            }
            double X = 0.0, Y = 0.0, Z = 0.0;
            for (size_t i = 0; i < kSpectralBands; ++i) {
                double D = static_cast<double>(mat.base_mask_spectrum[i])
                         + d[0] * static_cast<double>(mat.unit_dyes[0][i])
                         + d[1] * static_cast<double>(mat.unit_dyes[1][i])
                         + d[2] * static_cast<double>(mat.unit_dyes[2][i]);
                double s = static_cast<double>(viewing_lamp[i]) * std::exp(-D * kLn10);
                X += s * static_cast<double>(xBar[i]);
                Y += s * static_cast<double>(yBar[i]);
                Z += s * static_cast<double>(zBar[i]);
            }
            return std::array<double, 3>{X, Y, Z};
        };
        auto rawClear = evalRawXYZ({0.0f, 0.0f, 0.0f});
        auto rawLad   = evalRawXYZ({mat.nominal_midgrey_d[0], mat.nominal_midgrey_d[1], mat.nominal_midgrey_d[2]});
        double normClearY = std::max(rawClear[1], 1e-12);
        double normLadY   = std::max(rawLad[1], 1e-12);
        srcW = {rawLad[0] / normLadY, 1.0, rawLad[2] / normLadY};
        if (adapt_to_midgrey_18pct) {
            normScale = 0.18 / normLadY;
        } else {
            auto clearAdapt = bradfordAdaptXYZ(
                {rawClear[0] / normClearY, rawClear[1] / normClearY, rawClear[2] / normClearY},
                srcW, whitePointD65XYZ());
            auto clearRec = xyzToRec2020(clearAdapt);
            double peakC = std::max({clearRec[0], clearRec[1], clearRec[2], 1e-6});
            if (unmix_status_a_3d) {
                double p3R =  1.3435782501 * clearRec[0] - 0.2821796719 * clearRec[1] - 0.0613985782 * clearRec[2];
                double p3G = -0.0652974555 * clearRec[0] + 1.0757879164 * clearRec[1] - 0.0104904609 * clearRec[2];
                double p3B =  0.0028217873 * clearRec[0] - 0.0195984942 * clearRec[1] + 1.0167767069 * clearRec[2];
                peakC = std::max({p3R, p3G, p3B, 1e-6});
            }
            double gain = 1.0 / peakC;
            normScale = gain / normClearY;
        }
    } else {
        double wX = 0.0, wY = 0.0, wZ = 0.0;
        for (size_t i = 0; i < kSpectralBands; ++i) {
            double baseT = normalize_to_clear_base
                ? std::exp(-static_cast<double>(mat.base_mask_spectrum[i]) * kLn10)
                : 1.0;
            double s = static_cast<double>(viewing_lamp[i]) * baseT;
            wX += s * static_cast<double>(xBar[i]);
            wY += s * static_cast<double>(yBar[i]);
            wZ += s * static_cast<double>(zBar[i]);
        }
        double norm = std::max(wY, 1e-12);
        srcW = {wX / norm, wY / norm, wZ / norm};
        normScale = 1.0 / norm;
    }

    PrintToXYZBuildParamsGPU params{};
    params.lut_dim       = kDim;
    params.is_monochrome = (mat.layout == DensityLayout::MonoSilver) ? 1u : 0u;
    params.adapt_to_d65  = (adapt_to_d65 || adapt_to_lad_white || adapt_to_midgrey_18pct) ? 1u : 0u;
    params.callier_blend = callier_blend;
    params.d_max         = {mat.nominal_dmax[0], mat.nominal_dmax[1], mat.nominal_dmax[2], 0.0f};
    params.callier_q     = {mat.callier_q[0], mat.callier_q[1], mat.callier_q[2], mat.callier_q[3]};
    params.norm_and_flare = {static_cast<float>(normScale), 0.0f, 0.0f, 0.0f};
    computeBradfordMatrix(srcW, whitePointD65XYZ(), params.bradford_row0, params.bradford_row1, params.bradford_row2);

    uint64_t lutBytes = static_cast<uint64_t>(kDim) * kDim * kDim * sizeof(Float4);
    TextureDesc td{};
    td.width = kDim; td.height = kDim; td.depth = kDim;
    td.dim    = TextureDim::Tex3D;
    td.format = PixelFormat::RGBA32Float;
    td.usage  = TextureUsage::Sampled | TextureUsage::CopyDst;
    td.debug_label = unmix_status_a_3d ? "PrintToXYZLUT3D_StatusA_33" : "PrintToXYZLUT_33";
    auto tex = device_.createTexture(td);
    if (!tex.valid()) return {};

    bool ok = false;
    if (unmix_status_a_3d && mat.layout != DensityLayout::MonoSilver) {
        // Exact 3D nonnegative Status-A dye unmixing across all 33^3 reflection paper nodes (warm-started along X).
        // Eliminates 1D neutral-axis cross-channel contamination on saturated colors at 0 ms render-time overhead!
        std::array<Spectrum81, 3> dyes = {mat.unit_dyes[0], mat.unit_dyes[1], mat.unit_dyes[2]};
        auto unmixer = BaseAwareDyeUnmixer::forBasis(dyes, mat.base_mask_spectrum, IntegralBasis::StatusA);

        const double q0 = 1.0 + std::clamp(static_cast<double>(callier_blend), 0.0, 1.0) * (mat.callier_q[0] - 1.0);
        const double q1 = 1.0 + std::clamp(static_cast<double>(callier_blend), 0.0, 1.0) * (mat.callier_q[1] - 1.0);
        const double q2 = 1.0 + std::clamp(static_cast<double>(callier_blend), 0.0, 1.0) * (mat.callier_q[2] - 1.0);
        const bool doAdapt = (adapt_to_d65 || adapt_to_lad_white);
        const double invN1 = 1.0 / static_cast<double>(kDim - 1u);

        std::array<double, kSpectralBands> viewBaseX{}, viewBaseY{}, viewBaseZ{};
        std::array<double, kSpectralBands> qDye0{}, qDye1{}, qDye2{};
        for (size_t w = 0; w < kSpectralBands; ++w) {
            const double lb = static_cast<double>(viewing_lamp[w]) *
                              std::exp(-static_cast<double>(mat.base_mask_spectrum[w]) * kLn10);
            viewBaseX[w] = lb * static_cast<double>(xBar[w]);
            viewBaseY[w] = lb * static_cast<double>(yBar[w]);
            viewBaseZ[w] = lb * static_cast<double>(zBar[w]);
            qDye0[w] = q0 * static_cast<double>(mat.unit_dyes[0][w]) * kLn10;
            qDye1[w] = q1 * static_cast<double>(mat.unit_dyes[1][w]) * kLn10;
            qDye2[w] = q2 * static_cast<double>(mat.unit_dyes[2][w]) * kLn10;
        }

        std::vector<Float4> table(static_cast<size_t>(kDim) * kDim * kDim);
        parallelForIndex(kDim, [&](size_t zIdx) {
            const uint32_t z = static_cast<uint32_t>(zIdx);
            const double saB = (static_cast<double>(z) * invN1) * static_cast<double>(mat.nominal_dmax[2]);
            for (uint32_t y = 0; y < kDim; ++y) {
                const double saG = (static_cast<double>(y) * invN1) * static_cast<double>(mat.nominal_dmax[1]);
                std::array<double, 3> prevD = {0.0, 0.0, 0.0};
                bool hasPrev = false;
                for (uint32_t x = 0; x < kDim; ++x) {
                    const double saR = (static_cast<double>(x) * invN1) * static_cast<double>(mat.nominal_dmax[0]);
                    auto ures = unmixer.unmixNetDensity({saR, saG, saB}, false, hasPrev ? &prevD : nullptr, 1e-6);
                    prevD = ures.analytical_net_d;
                    hasPrev = true;

                    double X = 0.0, Y = 0.0, Z = 0.0;
                    const double p0 = prevD[0], p1 = prevD[1], p2 = prevD[2];
                    for (size_t w = 0; w < kSpectralBands; ++w) {
                        const double t = std::exp(-(p0 * qDye0[w] + p1 * qDye1[w] + p2 * qDye2[w]));
                        X += t * viewBaseX[w];
                        Y += t * viewBaseY[w];
                        Z += t * viewBaseZ[w];
                    }
                    X *= normScale;
                    Y *= normScale;
                    Z *= normScale;
                    if (doAdapt) {
                        double aX = params.bradford_row0.x * X + params.bradford_row0.y * Y + params.bradford_row0.z * Z;
                        double aY = params.bradford_row1.x * X + params.bradford_row1.y * Y + params.bradford_row1.z * Z;
                        double aZ = params.bradford_row2.x * X + params.bradford_row2.y * Y + params.bradford_row2.z * Z;
                        X = aX; Y = aY; Z = aZ;
                    }
                    size_t idx = (static_cast<size_t>(z) * kDim + y) * kDim + x;
                    table[idx] = {
                        static_cast<float>(std::log10(std::max(X, 1e-6))),
                        static_cast<float>(std::log10(std::max(Y, 1e-6))),
                        static_cast<float>(std::log10(std::max(Z, 1e-6))),
                        0.0f
                    };
                }
            }
        });

        auto stageBuf = device_.createBuffer({lutBytes, BufferUsage::CopySrc | BufferUsage::CopyDst, "PrintToXYZ3DStage"});
        if (stageBuf.valid()) {
            device_.uploadBuffer(stageBuf, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(table.data()), lutBytes));
            ok = device_.submitAndWait([&](IGpuCommandEncoder& enc) {
                enc.copyBufferToTexture3D(stageBuf, 0, kDim * sizeof(Float4), kDim * kDim * sizeof(Float4),
                                          tex, kDim, kDim, kDim);
            }, out_build_stats);
            device_.destroyBuffer(stageBuf);
        }
    } else {
        for (size_t w = 0; w < kSpectralBands; ++w) {
            params.base_and_lamp[w] = {mat.base_mask_spectrum[w], viewing_lamp[w], mat.unit_dyes[3][w], 0.0f};
            params.unit_dyes[w]     = {mat.unit_dyes[0][w], mat.unit_dyes[1][w], mat.unit_dyes[2][w], 0.0f};
            params.cie_cmf[w]       = {xBar[w], yBar[w], zBar[w], 0.0f};
        }

        auto ubo = device_.createBuffer({sizeof(params), BufferUsage::Uniform | BufferUsage::CopyDst, "PrintToXYZBuildUBO"});
        auto outBuf = device_.createBuffer({lutBytes, BufferUsage::Storage | BufferUsage::CopySrc, "PrintToXYZStage"});
        device_.uploadBuffer(ubo, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(&params), sizeof(params)));

        BufferBinding bufs[2] = {{ubo, 0}, {outBuf, 0}};
        BindGroup bg{bufs, {}, {}};
        ok = device_.submitAndWait([&](IGpuCommandEncoder& enc) {
            enc.dispatchCompute(pso_print_to_xyz_, bg, kDim, kDim, kDim, 4, 4, 4);
            enc.copyBufferToTexture3D(outBuf, 0, kDim * sizeof(Float4), kDim * kDim * sizeof(Float4),
                                      tex, kDim, kDim, kDim);
        }, out_build_stats);

        device_.destroyBuffer(ubo);
        device_.destroyBuffer(outBuf);
    }

    if (!ok) {
        device_.destroyTexture(tex);
        return {};
    }
    insertLru(key, tex);
    return tex;
}

std::array<float, 3> SpectralLUTCache::computeSilverReceiverAttenuation(const FilmMaterial& mat,
                                                                        const std::array<Spectrum81, 3>& recv_sens,
                                                                        const Spectrum81& lamp,
                                                                        float callier_blend) noexcept
{
    if (mat.layout != DensityLayout::ColorCMY_Silver) return {0.0f, 0.0f, 0.0f};
    double qAg = 1.0 + std::clamp(static_cast<double>(callier_blend), 0.0, 1.0) * (mat.callier_q[3] - 1.0);
    std::array<float, 3> out{0.0f, 0.0f, 0.0f};
    for (int c = 0; c < 3; ++c) {
        double e0 = 0.0, e1 = 0.0;
        for (size_t w = 0; w < kSpectralBands; ++w) {
            double D0 = mat.base_mask_spectrum[w]
                      + mat.nominal_midgrey_d[0] * mat.unit_dyes[0][w]
                      + mat.nominal_midgrey_d[1] * mat.unit_dyes[1][w]
                      + mat.nominal_midgrey_d[2] * mat.unit_dyes[2][w];
            double wt = static_cast<double>(lamp[w]) * static_cast<double>(recv_sens[c][w]);
            e0 += wt * std::exp(-D0 * kLn10);
            e1 += wt * std::exp(-(D0 + qAg * mat.unit_dyes[3][w]) * kLn10);
        }
        out[c] = static_cast<float>(std::log10(std::max(e0, 1e-30)) - std::log10(std::max(e1, 1e-30)));
    }
    return out;
}

std::array<float, 3> SpectralLUTCache::computeSilverXYZAttenuation(const FilmMaterial& mat,
                                                                   const Spectrum81& viewing_lamp,
                                                                   float callier_blend) noexcept
{
    const std::array<Spectrum81, 3> cmfs = {cieXBar(), cieYBar(), cieZBar()};
    return computeSilverReceiverAttenuation(mat, cmfs, viewing_lamp, callier_blend);
}

} // namespace film::graph
