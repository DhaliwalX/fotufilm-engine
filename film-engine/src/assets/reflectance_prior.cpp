#include "film/assets/reflectance_prior.hpp"
#include "film/assets/spectral.hpp"

#include <algorithm>
#include <cmath>
#include <cstring>
#include <fstream>
#include <limits>
#if defined(__APPLE__)
#include <dispatch/dispatch.h>
#elif !defined(__EMSCRIPTEN__)
#include <thread>
#endif

namespace film::assets {

namespace {

uint32_t readU32LE(const uint8_t* p) noexcept {
    return static_cast<uint32_t>(p[0])
         | (static_cast<uint32_t>(p[1]) << 8)
         | (static_cast<uint32_t>(p[2]) << 16)
         | (static_cast<uint32_t>(p[3]) << 24);
}

float readF32LE(const uint8_t* p) noexcept {
    uint32_t bits = readU32LE(p);
    float val = 0.0f;
    std::memcpy(&val, &bits, sizeof(float));
    return val;
}

uint64_t fnv1aBytes(const uint8_t* p, size_t n) noexcept {
    uint64_t h = 14695981039346656037ull;
    for (size_t i = 0; i < n; ++i) {
        h ^= p[i];
        h *= 1099511628211ull;
    }
    return h;
}

struct SpectralLocusPolygon {
    std::vector<size_t>                bands;
    std::vector<std::array<double, 3>> chroma;

    SpectralLocusPolygon() {
        const auto& xBar = cieXBar();
        const auto& yBar = cieYBar();
        const auto& zBar = cieZBar();
        for (size_t i = 0; i < kSpectralBands; ++i) {
            if (yBar[i] >= 0.01f) {
                bands.push_back(i);
                auto rgb = xyzToRec2020({static_cast<double>(xBar[i]),
                                         static_cast<double>(yBar[i]),
                                         static_cast<double>(zBar[i])});
                double invY = 1.0 / static_cast<double>(yBar[i]);
                chroma.push_back({rgb[0] * invY - 1.0, rgb[1] * invY - 1.0, rgb[2] * invY - 1.0});
            }
        }
    }

    struct Hit {
        double reach      = 0.0;
        size_t lower_band = 0;
        size_t upper_band = 0;
        double upper_share = 0.0;
    };

    bool boundary(const std::array<double, 3>& direction, Hit& out) const noexcept {
        bool found = false;
        const size_t count = chroma.size();
        for (size_t lower = 0; lower < count; ++lower) {
            const size_t upper = (lower + 1) % count;
            const auto& from = chroma[lower];
            const std::array<double, 3> edge = {
                chroma[upper][0] - from[0],
                chroma[upper][1] - from[1],
                chroma[upper][2] - from[2]
            };
            const double det = -direction[0] * edge[1] + edge[0] * direction[1];
            if (std::abs(det) <= 1e-18) continue;
            const double alpha = (-from[0] * edge[1] + edge[0] * from[1]) / det;
            const double beta  = (direction[0] * from[1] - direction[1] * from[0]) / det;
            if (alpha <= 0.0 || beta < -1e-9 || beta > 1.0 + 1e-9) continue;
            if (!found || alpha < out.reach) {
                found = true;
                out.reach       = alpha;
                out.lower_band  = bands[lower];
                out.upper_band  = bands[upper];
                out.upper_share = std::clamp(beta, 0.0, 1.0);
            }
        }
        return found;
    }
};

const SpectralLocusPolygon& sharedLocus() noexcept {
    static const SpectralLocusPolygon poly;
    return poly;
}

} // namespace

std::shared_ptr<ReflectancePriorRPR1> ReflectancePriorRPR1::loadBuffer(std::span<const uint8_t> bytes) {
    if (bytes.size() < 24) return nullptr;
    if (bytes[0] != 'R' || bytes[1] != 'P' || bytes[2] != 'R' || bytes[3] != '1') return nullptr;

    const uint32_t dim         = readU32LE(bytes.data() + 4);
    const uint32_t bandCount   = readU32LE(bytes.data() + 8);
    const uint32_t sourceCount = readU32LE(bytes.data() + 12);
    const float    anchor      = readF32LE(bytes.data() + 16);
    const uint32_t valueCount  = readU32LE(bytes.data() + 20);

    if (dim < 2 || dim > 256 || bandCount != kSpectralBands || sourceCount == 0) return nullptr;
    if (!std::isfinite(anchor) || anchor <= 0.0f) return nullptr;

    const uint64_t expectedCount = 3ull * dim * dim * bandCount;
    if (valueCount != expectedCount) return nullptr;
    if (bytes.size() != 24ull + expectedCount * 4ull) return nullptr;

    auto table = std::make_shared<ReflectancePriorRPR1>();
    table->dimension_    = dim;
    table->source_count_ = sourceCount;
    table->anchor_       = anchor;
    table->content_hash_ = fnv1aBytes(bytes.data(), bytes.size());
    table->data_.resize(static_cast<size_t>(expectedCount));

    const uint8_t* ptr = bytes.data() + 24;
    for (size_t i = 0; i < table->data_.size(); ++i) {
        const float v = readF32LE(ptr + i * 4);
        if (!std::isfinite(v) || v < 0.0f || v > 1.0f) return nullptr;
        table->data_[i] = v;
    }
    return table;
}

std::shared_ptr<ReflectancePriorRPR1> ReflectancePriorRPR1::loadFile(const char* path) {
    if (!path || path[0] == '\0') return nullptr;
    std::ifstream ifs(path, std::ios::binary | std::ios::ate);
    if (!ifs) return nullptr;
    const std::streamsize size = ifs.tellg();
    if (size < 24 || size > 64 * 1024 * 1024) return nullptr;
    std::vector<uint8_t> buf(static_cast<size_t>(size));
    ifs.seekg(0, std::ios::beg);
    if (!ifs.read(reinterpret_cast<char*>(buf.data()), size)) return nullptr;
    return loadBuffer(buf);
}

Spectrum81 ReflectancePriorRPR1::evalReflectance(const std::array<float, 3>& linear_rec2020) const noexcept {
    Spectrum81 spec{};
    const float r = std::max(linear_rec2020[0], 0.0f);
    const float g = std::max(linear_rec2020[1], 0.0f);
    const float b = std::max(linear_rec2020[2], 0.0f);
    const float peak = std::max({r, g, b});
    if (peak <= 0.0f || dimension_ < 2) return spec;

    const float rayScale = peak / anchor_;
    const float anchored[3] = {r / rayScale, g / rayScale, b / rayScale};
    uint32_t dom = 0;
    if (anchored[1] >= anchored[dom]) dom = 1;
    if (anchored[2] >= anchored[dom]) dom = 2;

    const float extent = static_cast<float>(dimension_ - 1);
    const float x = std::clamp(anchored[(dom + 1) % 3] / anchor_ * extent, 0.0f, extent);
    const float y = std::clamp(anchored[(dom + 2) % 3] / anchor_ * extent, 0.0f, extent);
    const uint32_t xi = std::min(static_cast<uint32_t>(x), dimension_ - 2);
    const uint32_t yi = std::min(static_cast<uint32_t>(y), dimension_ - 2);
    const float xf = x - static_cast<float>(xi);
    const float yf = y - static_cast<float>(yi);

    const size_t strideX = kSpectralBands;
    const size_t strideY = static_cast<size_t>(dimension_) * strideX;
    const size_t base = (static_cast<size_t>(dom) * dimension_ + yi) * strideY + static_cast<size_t>(xi) * strideX;

    const float* p00 = data_.data() + base;
    const float* p10 = p00 + strideX;
    const float* p01 = p00 + strideY;
    const float* p11 = p01 + strideX;

    for (size_t band = 0; band < kSpectralBands; ++band) {
        const float lo = p00[band] + xf * (p10[band] - p00[band]);
        const float hi = p01[band] + xf * (p11[band] - p01[band]);
        spec[band] = std::max((lo + yf * (hi - lo)) * rayScale, 0.0f);
    }
    return spec;
}

std::array<float, 3> ReflectancePriorRPR1::evalDomainExposure(const std::array<float, 3>& ap0_unit,
                                                              const std::array<Spectrum81, 3>& film_sens,
                                                              const Spectrum81& scene_illum,
                                                              const Spectrum81& ref_illum,
                                                              float projection_margin) const noexcept
{
    const auto& yBar = cieYBar();
    double sceneY = 0.0, refY = 0.0;
    for (size_t i = 0; i < kSpectralBands; ++i) {
        sceneY += static_cast<double>(scene_illum[i]) * static_cast<double>(yBar[i]);
        refY   += static_cast<double>(ref_illum[i])   * static_cast<double>(yBar[i]);
    }
    sceneY = std::max(sceneY, 1e-12);
    refY   = std::max(refY,   1e-12);

    std::array<double, 3> refDenom{0.0, 0.0, 0.0};
    for (size_t i = 0; i < kSpectralBands; ++i) {
        const double rLight = static_cast<double>(ref_illum[i]) / refY;
        for (int c = 0; c < 3; ++c) {
            refDenom[c] += rLight * static_cast<double>(film_sens[c][i]);
        }
    }
    for (int c = 0; c < 3; ++c) refDenom[c] = std::max(refDenom[c], 1e-12);

    auto anchoredExposure = [&](const std::array<float, 3>& c) -> std::array<float, 3> {
        const float p = std::max({c[0], c[1], c[2]});
        if (p <= 0.0f) return {0.0f, 0.0f, 0.0f};
        const float rad = p / anchor_;
        const Spectrum81 refl = evalReflectance({c[0] / rad, c[1] / rad, c[2] / rad});
        std::array<double, 3> acc{0.0, 0.0, 0.0};
        for (size_t i = 0; i < kSpectralBands; ++i) {
            const double w = static_cast<double>(refl[i]) * (static_cast<double>(scene_illum[i]) / sceneY);
            acc[0] += w * static_cast<double>(film_sens[0][i]);
            acc[1] += w * static_cast<double>(film_sens[1][i]);
            acc[2] += w * static_cast<double>(film_sens[2][i]);
        }
        return {
            static_cast<float>((acc[0] / refDenom[0]) * rad),
            static_cast<float>((acc[1] / refDenom[1]) * rad),
            static_cast<float>((acc[2] / refDenom[2]) * rad)
        };
    };

    auto extrapolated = [](const std::array<float, 3>& face,
                           const std::array<float, 3>& mirror,
                           float slope_scale) -> std::array<float, 3> {
        return {
            std::max(face[0] + (face[0] - mirror[0]) * slope_scale, 0.0f),
            std::max(face[1] + (face[1] - mirror[1]) * slope_scale, 0.0f),
            std::max(face[2] + (face[2] - mirror[2]) * slope_scale, 0.0f)
        };
    };

    const auto rgbD = ap0D65ToRec2020({static_cast<double>(ap0_unit[0]),
                                       static_cast<double>(ap0_unit[1]),
                                       static_cast<double>(ap0_unit[2])});
    const std::array<float, 3> rgb = {
        static_cast<float>(rgbD[0]),
        static_cast<float>(rgbD[1]),
        static_cast<float>(rgbD[2])
    };
    const float peak    = std::max({rgb[0], rgb[1], rgb[2]});
    const float binding = std::min({rgb[0], rgb[1], rgb[2]});

    if (binding >= -1e-6f * std::max(peak, 1.0f)) {
        return anchoredExposure({std::max(rgb[0], 0.0f), std::max(rgb[1], 0.0f), std::max(rgb[2], 0.0f)});
    }

    const float lum = 0.2627002f * rgb[0] + 0.6779981f * rgb[1] + 0.0593017f * rgb[2];
    if (lum <= 0.0f) return {0.0f, 0.0f, 0.0f};

    float cube = 1.0f;
    int bindingCh = 0;
    int peakCh    = 0;
    for (int ch = 0; ch < 3; ++ch) {
        if (rgb[ch] < 0.0f) {
            const float reach = lum / (lum - rgb[ch]);
            if (reach < cube) {
                cube = reach;
                bindingCh = ch;
            }
        }
        if (rgb[ch] > rgb[peakCh]) peakCh = ch;
    }

    const std::array<float, 3> face = {
        std::max(lum + cube * (rgb[0] - lum), 0.0f),
        std::max(lum + cube * (rgb[1] - lum), 0.0f),
        std::max(lum + cube * (rgb[2] - lum), 0.0f)
    };

    auto continuation = [&](float ray_param) -> std::pair<std::array<float, 3>, float> {
        const float delta = std::max(ray_param - cube, 0.0f);
        if (delta <= 1e-7f) return {face, 0.0f};
        const float step = std::min(delta, 0.25f * cube);
        const float t = cube - step;
        const std::array<float, 3> inner = {
            std::max(lum + t * (rgb[0] - lum), 0.0f),
            std::max(lum + t * (rgb[1] - lum), 0.0f),
            std::max(lum + t * (rgb[2] - lum), 0.0f)
        };
        return {inner, delta / step};
    };

    const float margin = projection_margin;
    if (binding >= -margin * peak) {
        const auto [mirror, scale] = continuation(1.0f);
        return extrapolated(anchoredExposure(face), anchoredExposure(mirror), scale);
    }

    const std::array<double, 3> direction = {
        static_cast<double>(rgb[0]) / static_cast<double>(lum) - 1.0,
        static_cast<double>(rgb[1]) / static_cast<double>(lum) - 1.0,
        static_cast<double>(rgb[2]) / static_cast<double>(lum) - 1.0
    };
    SpectralLocusPolygon::Hit hit{};
    if (!sharedLocus().boundary(direction, hit)) {
        const auto [mirror, scale] = continuation(1.0f);
        return extrapolated(anchoredExposure(face), anchoredExposure(mirror), scale);
    }

    const float depth = lum - rgb[bindingCh];
    const float rise  = rgb[peakCh] - lum;
    const float denom = depth - margin * rise;
    if (denom <= 1e-6f) return {0.0f, 0.0f, 0.0f};

    const float start = lum * (1.0f + margin) / denom;
    const float reach = static_cast<float>(hit.reach);
    const float end   = std::max(reach, start + 0.5f * std::max(start - cube, 1e-4f));
    const float share = std::clamp((1.0f - start) / (end - start), 0.0f, 1.0f);

    const auto [mirror, scale] = continuation(start);
    const auto edge = extrapolated(anchoredExposure(face), anchoredExposure(mirror), scale);

    // Monochromatic exposure scaled to match the luminance of a white reflectance of `lum` under scene_illum
    const double target     = static_cast<double>(lum); // sum(scene_illum / sceneY * yBar) == 1.0
    const double lowerPower = (1.0 - hit.upper_share) * target / std::max(static_cast<double>(yBar[hit.lower_band]), 1e-12);
    const double upperPower = hit.upper_share * target / std::max(static_cast<double>(yBar[hit.upper_band]), 1e-12);

    std::array<float, 3> mono{};
    for (int c = 0; c < 3; ++c) {
        const double e = lowerPower * static_cast<double>(film_sens[c][hit.lower_band])
                       + upperPower * static_cast<double>(film_sens[c][hit.upper_band]);
        mono[c] = static_cast<float>(e / refDenom[c]);
    }
    return {
        (1.0f - share) * edge[0] + share * mono[0],
        (1.0f - share) * edge[1] + share * mono[1],
        (1.0f - share) * edge[2] + share * mono[2]
    };
}

void ReflectancePriorRPR1::evalDomainExposureTable(uint32_t grid_n,
                                                   const std::array<Spectrum81, 3>& film_sens,
                                                   const Spectrum81& scene_illum,
                                                   const Spectrum81& ref_illum,
                                                   float projection_margin,
                                                   float* out_rgba4) const noexcept
{
    if (!out_rgba4 || grid_n < 2u || dimension_ < 2u) return;

    const auto& yBar = cieYBar();
    double sceneY = 0.0, refY = 0.0;
    for (size_t i = 0; i < kSpectralBands; ++i) {
        sceneY += static_cast<double>(scene_illum[i]) * static_cast<double>(yBar[i]);
        refY   += static_cast<double>(ref_illum[i])   * static_cast<double>(yBar[i]);
    }
    sceneY = std::max(sceneY, 1e-12);
    refY   = std::max(refY,   1e-12);

    std::array<double, 3> refDenom{0.0, 0.0, 0.0};
    for (size_t i = 0; i < kSpectralBands; ++i) {
        const double rLight = static_cast<double>(ref_illum[i]) / refY;
        for (int c = 0; c < 3; ++c) {
            refDenom[c] += rLight * static_cast<double>(film_sens[c][i]);
        }
    }
    for (int c = 0; c < 3; ++c) refDenom[c] = std::max(refDenom[c], 1e-12);

    // Pre-bake combined per-band weights: (scene_illum / sceneY) * film_sens[c] / refDenom[c]
    std::array<std::array<float, kSpectralBands>, 3> weightedSens{};
    for (size_t i = 0; i < kSpectralBands; ++i) {
        const double sLight = static_cast<double>(scene_illum[i]) / sceneY;
        for (int c = 0; c < 3; ++c) {
            weightedSens[c][i] = static_cast<float>((sLight * static_cast<double>(film_sens[c][i])) / refDenom[c]);
        }
    }

    // Pre-project every (face, y, x) node of the RPR1 prior table from 81 bands -> 3 RGB exposure channels ONCE!
    // Since bilinear interpolation in `evalReflectance` is linear, projecting the 3*D*D prior nodes first gives
    // an EXACT algebraic reduction: 3*D*D*81 ops ONCE instead of 3*33*33*81 ops per LUT node (exact to float32 ULP)!
    const size_t priorNodes = static_cast<size_t>(3u) * dimension_ * dimension_;
    std::vector<std::array<float, 3>> projectedPrior(priorNodes);
    const float* rawData = data_.data();
    for (size_t n = 0; n < priorNodes; ++n) {
        const float* spec = rawData + n * kSpectralBands;
        float a0 = 0.0f, a1 = 0.0f, a2 = 0.0f;
        for (size_t b = 0; b < kSpectralBands; ++b) {
            const float r = spec[b];
            a0 += r * weightedSens[0][b];
            a1 += r * weightedSens[1][b];
            a2 += r * weightedSens[2][b];
        }
        projectedPrior[n] = {a0, a1, a2};
    }

    // Ensure singleton SpectralLocusPolygon is initialized before parallel worker dispatch
    const auto& locus = sharedLocus();
    const float invN1 = 1.0f / static_cast<float>(grid_n - 1u);
    const float extent = static_cast<float>(dimension_ - 1u);
    const uint32_t dim = dimension_;
    const float anchorVal = anchor_;

    auto evalRow = [&](size_t rowIdx) noexcept {
        const uint32_t face = static_cast<uint32_t>(rowIdx / grid_n);
        const uint32_t y    = static_cast<uint32_t>(rowIdx % grid_n);
        const float v = static_cast<float>(y) * invN1;

        auto anchoredExposure = [&](const std::array<float, 3>& c) noexcept -> std::array<float, 3> {
            const float r = std::max(c[0], 0.0f);
            const float g = std::max(c[1], 0.0f);
            const float b = std::max(c[2], 0.0f);
            const float peak = std::max({r, g, b});
            if (peak <= 0.0f) return {0.0f, 0.0f, 0.0f};
            const float rayScale = peak / anchorVal;
            const float anchored[3] = {r / rayScale, g / rayScale, b / rayScale};
            uint32_t dom = 0;
            if (anchored[1] >= anchored[dom]) dom = 1;
            if (anchored[2] >= anchored[dom]) dom = 2;

            const float fx = std::clamp(anchored[(dom + 1) % 3] / anchorVal * extent, 0.0f, extent);
            const float fy = std::clamp(anchored[(dom + 2) % 3] / anchorVal * extent, 0.0f, extent);
            const uint32_t xi = std::min(static_cast<uint32_t>(fx), dim - 2u);
            const uint32_t yi = std::min(static_cast<uint32_t>(fy), dim - 2u);
            const float xf = fx - static_cast<float>(xi);
            const float yf = fy - static_cast<float>(yi);

            const size_t base = (static_cast<size_t>(dom) * dim + yi) * dim + xi;
            const auto& p00 = projectedPrior[base];
            const auto& p10 = projectedPrior[base + 1];
            const auto& p01 = projectedPrior[base + dim];
            const auto& p11 = projectedPrior[base + dim + 1];

            std::array<float, 3> out{};
            for (int ch = 0; ch < 3; ++ch) {
                const float lo = p00[ch] + xf * (p10[ch] - p00[ch]);
                const float hi = p01[ch] + xf * (p11[ch] - p01[ch]);
                out[ch] = std::max(lo + yf * (hi - lo), 0.0f) * rayScale;
            }
            return out;
        };

        auto extrapolated = [](const std::array<float, 3>& faceVal,
                               const std::array<float, 3>& mirrorVal,
                               float slope_scale) noexcept -> std::array<float, 3> {
            return {
                std::max(faceVal[0] + (faceVal[0] - mirrorVal[0]) * slope_scale, 0.0f),
                std::max(faceVal[1] + (faceVal[1] - mirrorVal[1]) * slope_scale, 0.0f),
                std::max(faceVal[2] + (faceVal[2] - mirrorVal[2]) * slope_scale, 0.0f)
            };
        };

        for (uint32_t x = 0; x < grid_n; ++x) {
            const float u = static_cast<float>(x) * invN1;
            std::array<float, 3> ap0{};
            if (face == 0u)      ap0 = {1.0f, u, v};
            else if (face == 1u) ap0 = {u, 1.0f, v};
            else                 ap0 = {u, v, 1.0f};

            const auto rgbD = ap0D65ToRec2020({static_cast<double>(ap0[0]),
                                               static_cast<double>(ap0[1]),
                                               static_cast<double>(ap0[2])});
            const std::array<float, 3> rgb = {
                static_cast<float>(rgbD[0]),
                static_cast<float>(rgbD[1]),
                static_cast<float>(rgbD[2])
            };
            const float peak    = std::max({rgb[0], rgb[1], rgb[2]});
            const float binding = std::min({rgb[0], rgb[1], rgb[2]});

            std::array<float, 3> res{0.0f, 0.0f, 0.0f};
            if (binding >= -1e-6f * std::max(peak, 1.0f)) {
                res = anchoredExposure({std::max(rgb[0], 0.0f), std::max(rgb[1], 0.0f), std::max(rgb[2], 0.0f)});
            } else {
                const float lum = 0.2627002f * rgb[0] + 0.6779981f * rgb[1] + 0.0593017f * rgb[2];
                if (lum > 0.0f) {
                    float cube = 1.0f;
                    int bindingCh = 0;
                    int peakCh    = 0;
                    for (int ch = 0; ch < 3; ++ch) {
                        if (rgb[ch] < 0.0f) {
                            const float reach = lum / (lum - rgb[ch]);
                            if (reach < cube) {
                                cube = reach;
                                bindingCh = ch;
                            }
                        }
                        if (rgb[ch] > rgb[peakCh]) peakCh = ch;
                    }
                    const std::array<float, 3> facePt = {
                        std::max(lum + cube * (rgb[0] - lum), 0.0f),
                        std::max(lum + cube * (rgb[1] - lum), 0.0f),
                        std::max(lum + cube * (rgb[2] - lum), 0.0f)
                    };
                    auto continuation = [&](float ray_param) noexcept -> std::pair<std::array<float, 3>, float> {
                        const float delta = std::max(ray_param - cube, 0.0f);
                        if (delta <= 1e-7f) return {facePt, 0.0f};
                        const float step = std::min(delta, 0.25f * cube);
                        const float t = cube - step;
                        const std::array<float, 3> inner = {
                            std::max(lum + t * (rgb[0] - lum), 0.0f),
                            std::max(lum + t * (rgb[1] - lum), 0.0f),
                            std::max(lum + t * (rgb[2] - lum), 0.0f)
                        };
                        return {inner, delta / step};
                    };
                    if (binding >= -projection_margin * peak) {
                        const auto [mirror, scale] = continuation(1.0f);
                        res = extrapolated(anchoredExposure(facePt), anchoredExposure(mirror), scale);
                    } else {
                        const std::array<double, 3> direction = {
                            static_cast<double>(rgb[0]) / static_cast<double>(lum) - 1.0,
                            static_cast<double>(rgb[1]) / static_cast<double>(lum) - 1.0,
                            static_cast<double>(rgb[2]) / static_cast<double>(lum) - 1.0
                        };
                        SpectralLocusPolygon::Hit hit{};
                        if (!locus.boundary(direction, hit)) {
                            const auto [mirror, scale] = continuation(1.0f);
                            res = extrapolated(anchoredExposure(facePt), anchoredExposure(mirror), scale);
                        } else {
                            const float depth = lum - rgb[bindingCh];
                            const float rise  = rgb[peakCh] - lum;
                            const float denom = depth - projection_margin * rise;
                            if (denom > 1e-6f) {
                                const float start = lum * (1.0f + projection_margin) / denom;
                                const float reach = static_cast<float>(hit.reach);
                                const float end   = std::max(reach, start + 0.5f * std::max(start - cube, 1e-4f));
                                const float share = std::clamp((1.0f - start) / (end - start), 0.0f, 1.0f);
                                const auto [mirror, scale] = continuation(start);
                                const auto edge = extrapolated(anchoredExposure(facePt), anchoredExposure(mirror), scale);
                                const double target     = static_cast<double>(lum);
                                const double lowerPower = (1.0 - hit.upper_share) * target / std::max(static_cast<double>(yBar[hit.lower_band]), 1e-12);
                                const double upperPower = hit.upper_share * target / std::max(static_cast<double>(yBar[hit.upper_band]), 1e-12);
                                std::array<float, 3> mono{};
                                for (int c = 0; c < 3; ++c) {
                                    const double e = lowerPower * static_cast<double>(film_sens[c][hit.lower_band])
                                                   + upperPower * static_cast<double>(film_sens[c][hit.upper_band]);
                                    mono[c] = static_cast<float>(e / refDenom[c]);
                                }
                                res = {
                                    (1.0f - share) * edge[0] + share * mono[0],
                                    (1.0f - share) * edge[1] + share * mono[1],
                                    (1.0f - share) * edge[2] + share * mono[2]
                                };
                            }
                        }
                    }
                }
            }
            const size_t idx = ((static_cast<size_t>(face) * grid_n + y) * grid_n + x) * 4u;
            out_rgba4[idx]     = res[0];
            out_rgba4[idx + 1] = res[1];
            out_rgba4[idx + 2] = res[2];
            out_rgba4[idx + 3] = 1.0f;
        }
    };

    const size_t totalRows = static_cast<size_t>(3u) * grid_n;
#if defined(__APPLE__)
    struct Ctx { decltype(evalRow)* fn; };
    Ctx ctx{&evalRow};
    dispatch_apply_f(totalRows, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), &ctx,
                     [](void* p, size_t i) { (*static_cast<Ctx*>(p)->fn)(i); });
#else
    for (size_t i = 0; i < totalRows; ++i) evalRow(i);
#endif
}

} // namespace film::assets
