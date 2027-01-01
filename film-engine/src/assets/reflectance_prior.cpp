#include "film/assets/reflectance_prior.hpp"
#include "film/assets/spectral.hpp"

#include <algorithm>
#include <cmath>
#include <cstring>
#include <fstream>
#include <limits>
#include <utility>
#if defined(__APPLE__)
#include <dispatch/dispatch.h>
#elif !defined(__EMSCRIPTEN__)
#include <thread>
#endif

namespace film::assets {

namespace {

uint16_t readU16LE(const uint8_t* p) noexcept {
    return static_cast<uint16_t>(p[0]) | (static_cast<uint16_t>(p[1]) << 8);
}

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

float decodeHalfLE(uint16_t h) noexcept {
    const uint32_t sign = (static_cast<uint32_t>(h) & 0x8000u) << 16;
    const uint32_t exp  = (h >> 10) & 0x1Fu;
    const uint32_t mant = h & 0x03FFu;
    uint32_t fbits = 0;
    if (exp == 0u) {
        if (mant == 0u) {
            fbits = sign;
        } else {
            // Subnormal half -> normal float32
            int e = -14;
            uint32_t m = mant;
            while ((m & 0x0400u) == 0u) {
                m <<= 1;
                --e;
            }
            m &= 0x03FFu;
            fbits = sign | (static_cast<uint32_t>(e + 127) << 23) | (m << 13);
        }
    } else if (exp == 0x1Fu) {
        fbits = sign | 0x7F800000u | (mant << 13);
    } else {
        fbits = sign | ((exp + 112u) << 23) | (mant << 13);
    }
    float out = 0.0f;
    std::memcpy(&out, &fbits, sizeof(float));
    return out;
}

uint64_t fnv1aBytes(const uint8_t* p, size_t n) noexcept {
    uint64_t h = 14695981039346656037ull;
    for (size_t i = 0; i < n; ++i) {
        h ^= p[i];
        h *= 1099511628211ull;
    }
    return h;
}

inline void catmullWeights(double t, double w[4]) noexcept {
    const double t2 = t * t;
    const double t3 = t2 * t;
    w[0] = -0.5 * t + t2 - 0.5 * t3;
    w[1] =  1.0 - 2.5 * t2 + 1.5 * t3;
    w[2] =  0.5 * t + 2.0 * t2 - 1.5 * t3;
    w[3] = -0.5 * t2 + 0.5 * t3;
}

inline void softPassiveFraction(double y, double ceiling, double band,
                                double& out_y_pass_frac, double& out_passive_share) noexcept {
    if (y <= 0.0 || ceiling <= 1e-6) {
        out_y_pass_frac   = 0.0;
        out_passive_share = 0.0;
        return;
    }
    const double r  = y / ceiling;
    const double lo = 1.0 - band;
    const double hi = 1.0 + band;
    if (r <= lo) {
        out_y_pass_frac   = r;
        out_passive_share = 1.0;
    } else if (r >= hi) {
        out_y_pass_frac   = 1.0;
        out_passive_share = 1.0 / r;
    } else {
        const double u = std::clamp((r - lo) / std::max(2.0 * band, 1e-6), 0.0, 1.0);
        out_y_pass_frac   = r - band * u * u;
        out_passive_share = out_y_pass_frac / r;
    }
}

// Fill invalid cells on an F x F face with their nearest valid Euclidean neighbor.
// Used only for the small corner regions outside the spectral locus / MacAdam solid (F <= 65).
template <size_t C>
void fillNearestValid2D(uint32_t F, const std::vector<uint8_t>& valid_mask,
                        std::vector<std::array<double, C>>& grid) noexcept {
    std::vector<uint32_t> validIdx;
    validIdx.reserve(static_cast<size_t>(F) * F);
    bool hasInvalid = false;
    for (uint32_t i = 0; i < F * F; ++i) {
        if (valid_mask[i]) validIdx.push_back(i);
        else hasInvalid = true;
    }
    if (!hasInvalid || validIdx.empty()) return;

    for (uint32_t v = 0; v < F; ++v) {
        for (uint32_t u = 0; u < F; ++u) {
            const uint32_t idx = v * F + u;
            if (valid_mask[idx]) continue;
            int bestD2 = std::numeric_limits<int>::max();
            uint32_t bestIdx = validIdx[0];
            for (uint32_t vi : validIdx) {
                const int dv = static_cast<int>(vi / F) - static_cast<int>(v);
                const int du = static_cast<int>(vi % F) - static_cast<int>(u);
                const int d2 = dv * dv + du * du;
                if (d2 < bestD2) {
                    bestD2 = d2;
                    bestIdx = vi;
                }
            }
            grid[idx] = grid[bestIdx];
        }
    }
}

// Build cross-seam padded (F+2) x (F+2) buffer for all 3 cube faces and perform separable
// Catmull-Rom bicubic upsampling to out_n x out_n, matching Python `_pad_cross_seam` + `_catmull_padded_2d`.
template <size_t C>
void upsampleCrossSeamCatmull(uint32_t F, uint32_t out_n, bool log_peak_shift,
                              const std::array<std::vector<std::array<double, C>>, 3>& src,
                              std::array<std::vector<std::array<double, C>>, 3>& dst) noexcept {
    const uint32_t P = F + 2u;
    const double h = 1.0 / static_cast<double>(F - 1u);
    const double inv1ph = 1.0 / (1.0 + h);
    const double addLog = log_peak_shift ? std::log(1.0 + h) : 0.0;

    auto sampleLinearFace = [&](int nf, double fv, double fu) noexcept -> std::array<double, C> {
        const double cu = std::clamp(fu, 0.0, static_cast<double>(F - 1u));
        const double cv = std::clamp(fv, 0.0, static_cast<double>(F - 1u));
        const uint32_t iu = std::min(static_cast<uint32_t>(cu), F - 2u);
        const uint32_t iv = std::min(static_cast<uint32_t>(cv), F - 2u);
        const double tu = cu - static_cast<double>(iu);
        const double tv = cv - static_cast<double>(iv);
        const auto& c00 = src[nf][iv * F + iu];
        const auto& c10 = src[nf][iv * F + (iu + 1u)];
        const auto& c01 = src[nf][(iv + 1u) * F + iu];
        const auto& c11 = src[nf][(iv + 1u) * F + (iu + 1u)];
        std::array<double, C> r{};
        for (size_t k = 0; k < C; ++k) {
            const double lo = (1.0 - tu) * c00[k] + tu * c10[k];
            const double hi = (1.0 - tu) * c01[k] + tu * c11[k];
            r[k] = (1.0 - tv) * lo + tv * hi;
        }
        return r;
    };

    // Precompute 1D Catmull-Rom taps for out_n
    std::vector<uint32_t> p0(out_n);
    std::vector<std::array<double, 4>> w1d(out_n);
    const double scaleOut = static_cast<double>(F - 1u) / static_cast<double>(out_n - 1u);
    for (uint32_t i = 0; i < out_n; ++i) {
        const double coord = static_cast<double>(i) * scaleOut;
        const uint32_t i1 = std::min(static_cast<uint32_t>(coord), F - 2u);
        p0[i] = i1;
        catmullWeights(coord - static_cast<double>(i1), w1d[i].data());
    }

    std::vector<std::array<double, C>> pad(static_cast<size_t>(P) * P);
    std::vector<std::array<double, C>> tmp(static_cast<size_t>(P) * out_n);

    for (int f = 0; f < 3; ++f) {
        // Interior
        for (uint32_t v = 0; v < F; ++v) {
            for (uint32_t u = 0; u < F; ++u) {
                pad[(v + 1u) * P + (u + 1u)] = src[f][v * F + u];
            }
        }
        // Outer AP0 edges (u=-1, v=-1): linear continuation
        for (uint32_t v = 0; v < F; ++v) {
            for (size_t k = 0; k < C; ++k) {
                pad[(v + 1u) * P + 0u][k] = 2.0 * src[f][v * F + 0u][k] - src[f][v * F + 1u][k];
            }
        }
        for (uint32_t u = 0; u < F; ++u) {
            for (size_t k = 0; k < C; ++k) {
                pad[0u * P + (u + 1u)][k] = 2.0 * src[f][0u * F + u][k] - src[f][1u * F + u][k];
            }
        }
        for (size_t k = 0; k < C; ++k) {
            pad[0u][k] = 2.0 * pad[1u][k] - pad[2u][k];
        }
        // True cross-face seam edges (u=1+h -> face (f+1)%3, v=1+h -> face (f+2)%3)
        const int nf_u = (f + 1) % 3;
        const int nf_v = (f + 2) % 3;
        const double edgeCoord = static_cast<double>(F - 1u) * inv1ph;
        for (uint32_t idx = 0; idx < F; ++idx) {
            const double runCoord = static_cast<double>(idx) * inv1ph;
            auto sR = sampleLinearFace(nf_u, edgeCoord, runCoord);
            auto sT = sampleLinearFace(nf_v, runCoord, edgeCoord);
            for (size_t k = 0; k < C; ++k) {
                pad[(idx + 1u) * P + (F + 1u)][k] = sR[k] + addLog;
                pad[(F + 1u) * P + (idx + 1u)][k] = sT[k] + addLog;
            }
        }
        for (size_t k = 0; k < C; ++k) {
            pad[(F + 1u) * P + 0u][k]        = 2.0 * pad[(F + 1u) * P + 1u][k] - pad[(F + 1u) * P + 2u][k];
            pad[0u * P + (F + 1u)][k]        = 2.0 * pad[1u * P + (F + 1u)][k] - pad[2u * P + (F + 1u)][k];
            pad[(F + 1u) * P + (F + 1u)][k]  = 0.5 * (pad[(F + 1u) * P + F][k] + pad[F * P + (F + 1u)][k]);
        }

        // Separable Catmull-Rom: horizontal (u), then vertical (v)
        for (uint32_t rv = 0; rv < P; ++rv) {
            const auto* row = pad.data() + static_cast<size_t>(rv) * P;
            auto* outRow = tmp.data() + static_cast<size_t>(rv) * out_n;
            for (uint32_t ou = 0; ou < out_n; ++ou) {
                const uint32_t b = p0[ou];
                const auto& w = w1d[ou];
                std::array<double, C> acc{};
                for (size_t k = 0; k < C; ++k) {
                    acc[k] = w[0] * row[b][k] + w[1] * row[b + 1u][k]
                           + w[2] * row[b + 2u][k] + w[3] * row[b + 3u][k];
                }
                outRow[ou] = acc;
            }
        }
        dst[f].resize(static_cast<size_t>(out_n) * out_n);
        for (uint32_t ov = 0; ov < out_n; ++ov) {
            const uint32_t b = p0[ov];
            const auto& w = w1d[ov];
            const auto* r0 = tmp.data() + static_cast<size_t>(b) * out_n;
            const auto* r1 = tmp.data() + static_cast<size_t>(b + 1u) * out_n;
            const auto* r2 = tmp.data() + static_cast<size_t>(b + 2u) * out_n;
            const auto* r3 = tmp.data() + static_cast<size_t>(b + 3u) * out_n;
            auto* dRow = dst[f].data() + static_cast<size_t>(ov) * out_n;
            for (uint32_t ou = 0; ou < out_n; ++ou) {
                std::array<double, C> acc{};
                for (size_t k = 0; k < C; ++k) {
                    acc[k] = w[0] * r0[ou][k] + w[1] * r1[ou][k]
                           + w[2] * r2[ou][k] + w[3] * r3[ou][k];
                }
                dRow[ou] = acc;
            }
        }
    }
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

// Share of the scene's light a lens filter lets through in one band, with any exposure gain in it.
double filterAt(const Spectrum81* lens_filter, size_t band) noexcept {
    return lens_filter ? static_cast<double>((*lens_filter)[band]) : 1.0;
}

double filteredLight(const Spectrum81& scene_illum, const Spectrum81* lens_filter, size_t band) noexcept {
    return static_cast<double>(scene_illum[band]) * filterAt(lens_filter, band);
}

std::array<double, 3> rec2020ToAP0D65Double(const std::array<double, 3>& rgb) noexcept {
    return {
        0.670231843 * rgb[0] + 0.152168745 * rgb[1] + 0.177599412 * rgb[2],
        0.044501114 * rgb[0] + 0.854482372 * rgb[1] + 0.101016514 * rgb[2],
        0.000000000 * rgb[0] + 0.025777047 * rgb[1] + 0.974222953 * rgb[2]
    };
}

} // namespace

std::shared_ptr<ReflectancePriorRPR1> ReflectancePriorRPR1::loadBuffer(std::span<const uint8_t> bytes) {
    if (bytes.size() < 24) return nullptr;

    // ------------------------------------------------------------------
    // RPR3: 3D Relative-Ceiling Hierarchical Bayes Manifold + Prior Block
    // ------------------------------------------------------------------
    if (bytes[0] == 'R' && bytes[1] == 'P' && bytes[2] == 'R' && bytes[3] == '3') {
        constexpr size_t kHeaderSize = 72;
        if (bytes.size() < kHeaderSize) return nullptr;
        const uint8_t* p = bytes.data();

        const uint32_t ver       = readU32LE(p + 4);
        const uint32_t faceDim   = readU32LE(p + 8);
        const uint32_t albedoDim = readU32LE(p + 12);
        const uint32_t bandCount = readU32LE(p + 16);
        const uint32_t nullRank  = readU32LE(p + 20);
        const uint32_t experts   = readU32LE(p + 24);
        const uint32_t subRank   = readU32LE(p + 28);
        const uint32_t sources   = readU32LE(p + 32);
        // flags at p + 36
        const float passiveCeil  = readF32LE(p + 40);
        const float floorFrac    = readF32LE(p + 44);
        const float ceilSoftBand = readF32LE(p + 48);
        const float floorLum     = readF32LE(p + 52);
        const float emissionSpan = readF32LE(p + 56);
        const float oolSoftCap   = readF32LE(p + 60);

        if (ver != 1u || faceDim < 2u || faceDim > 256u || albedoDim < 3u || albedoDim > 64u) return nullptr;
        if (bandCount != kSpectralBands || nullRank == 0u || nullRank > 64u) return nullptr;
        if (experts == 0u || experts > 64u || subRank == 0u || subRank > kSpectralBands || sources == 0u) return nullptr;
        if (!std::isfinite(passiveCeil) || passiveCeil <= 0.0f || passiveCeil > 1.0f) return nullptr;
        if (!std::isfinite(floorFrac) || floorFrac <= 0.0f || floorFrac >= 1.0f) return nullptr;
        if (!std::isfinite(ceilSoftBand) || ceilSoftBand < 0.0f || ceilSoftBand >= 0.5f) return nullptr;
        if (!std::isfinite(floorLum) || floorLum <= 0.0f) return nullptr;

        const uint64_t passiveSlices = static_cast<uint64_t>(albedoDim) - 1ull;
        const uint64_t nFund   = 3ull * bandCount;
        const uint64_t nPsi    = static_cast<uint64_t>(nullRank) * bandCount;
        const uint64_t nCeil   = 3ull * faceDim * faceDim;
        const uint64_t nLocus  = 2ull * bandCount;
        const uint64_t nEmis   = 3ull * faceDim * faceDim * 3ull;
        const uint64_t nAlpha  = 3ull * passiveSlices * faceDim * faceDim * nullRank;

        const uint64_t nBasis    = static_cast<uint64_t>(subRank) * bandCount;
        const uint64_t nResTril  = (static_cast<uint64_t>(bandCount) * (bandCount + 1ull)) / 2ull;
        const uint64_t nLogPi    = experts;
        const uint64_t nResScale = experts;
        const uint64_t nExpMean  = static_cast<uint64_t>(experts) * bandCount;
        const uint64_t nSubTril  = static_cast<uint64_t>(experts) * ((static_cast<uint64_t>(subRank) * (subRank + 1ull)) / 2ull);

        const uint64_t expectedBytes = kHeaderSize
            + 4ull * (nFund + nPsi + nCeil + nLocus + nEmis + nBasis + nResTril + nLogPi + nResScale + nExpMean + nSubTril)
            + 2ull * nAlpha;
        if (bytes.size() != expectedBytes) return nullptr;

        auto table = std::make_shared<ReflectancePriorRPR1>();
        table->format_version_   = 3u;
        table->dimension_        = faceDim;
        table->albedo_dimension_ = albedoDim;
        table->null_rank_        = nullRank;
        table->source_count_     = sources;
        table->anchor_           = 0.18f;
        table->passive_ceiling_  = passiveCeil;
        table->floor_frac_       = floorFrac;
        table->ceil_soft_band_   = ceilSoftBand;
        table->floor_luminance_  = floorLum;
        table->content_hash_     = fnv1aBytes(bytes.data(), bytes.size());

        size_t off = kHeaderSize;
        auto readFloats = [&](size_t count, std::vector<float>& dst) -> bool {
            dst.resize(count);
            for (size_t i = 0; i < count; ++i) {
                const float v = readF32LE(p + off + i * 4);
                if (!std::isfinite(v)) return false;
                dst[i] = v;
            }
            off += count * 4;
            return true;
        };

        if (!readFloats(static_cast<size_t>(nFund),  table->fundamental_)) return nullptr;
        if (!readFloats(static_cast<size_t>(nPsi),   table->psi_))         return nullptr;
        if (!readFloats(static_cast<size_t>(nCeil),  table->ceiling_))     return nullptr;
        for (float c : table->ceiling_) if (c < 0.0f) return nullptr;
        if (!readFloats(static_cast<size_t>(nLocus), table->locus_))       return nullptr;
        if (!readFloats(static_cast<size_t>(nEmis),  table->emission_))    return nullptr;

        table->alpha_.resize(static_cast<size_t>(nAlpha));
        for (size_t i = 0; i < table->alpha_.size(); ++i) {
            const float v = decodeHalfLE(readU16LE(p + off + i * 2));
            if (!std::isfinite(v)) return nullptr;
            table->alpha_[i] = v;
        }
        off += static_cast<size_t>(nAlpha) * 2;

        // Unpack trailing generative prior block for GPU Tier 1B
        auto& gp = table->gen_prior_;
        gp.expert_count    = experts;
        gp.subspace_rank   = subRank;
        gp.passive_ceiling = passiveCeil;
        gp.floor_frac      = floorFrac;
        gp.ceil_soft_band  = ceilSoftBand;
        gp.floor_luminance = floorLum;
        gp.emission_span   = emissionSpan;
        gp.ool_soft_cap    = oolSoftCap;
        gp.locus           = table->locus_;

        if (!readFloats(static_cast<size_t>(nBasis), gp.shared_basis)) return nullptr;
        {
            std::vector<float> resTril;
            if (!readFloats(static_cast<size_t>(nResTril), resTril)) return nullptr;
            gp.residual_cov.assign(kSpectralBands * kSpectralBands, 0.0f);
            size_t k = 0;
            for (size_t r = 0; r < kSpectralBands; ++r) {
                for (size_t c = 0; c <= r; ++c) {
                    const float v = resTril[k++];
                    gp.residual_cov[r * kSpectralBands + c] = v;
                    gp.residual_cov[c * kSpectralBands + r] = v;
                }
            }
        }
        if (!readFloats(static_cast<size_t>(nLogPi),    gp.expert_log_pi))    return nullptr;
        if (!readFloats(static_cast<size_t>(nResScale), gp.expert_res_scale)) return nullptr;
        if (!readFloats(static_cast<size_t>(nExpMean),  gp.expert_mean))      return nullptr;
        {
            std::vector<float> subTril;
            if (!readFloats(static_cast<size_t>(nSubTril), subTril)) return nullptr;
            const size_t R = subRank;
            gp.expert_cov_sub.assign(static_cast<size_t>(experts) * R * R, 0.0f);
            size_t k = 0;
            for (uint32_t m = 0; m < experts; ++m) {
                float* dstM = gp.expert_cov_sub.data() + static_cast<size_t>(m) * R * R;
                for (size_t r = 0; r < R; ++r) {
                    for (size_t c = 0; c <= r; ++c) {
                        const float v = subTril[k++];
                        dstM[r * R + c] = v;
                        dstM[c * R + r] = v;
                    }
                }
            }
        }
        if (off != bytes.size() || !gp.valid()) return nullptr;
        return table;
    }

    // ------------------------------------------------------------------
    // RPR1: Legacy 2D Rec.2020 reflectance prior
    // ------------------------------------------------------------------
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
    table->format_version_   = 1u;
    table->dimension_        = dim;
    table->albedo_dimension_ = 1u;
    table->source_count_     = sourceCount;
    table->anchor_           = anchor;
    table->content_hash_     = fnv1aBytes(bytes.data(), bytes.size());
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
    if (isRPR3()) {
        const double r = static_cast<double>(linear_rec2020[0]);
        const double g = static_cast<double>(linear_rec2020[1]);
        const double b = static_cast<double>(linear_rec2020[2]);
        const double lum = 0.2627002 * r + 0.6779981 * g + 0.0593017 * b;
        if (!(lum > 0.0) || dimension_ < 2u) return spec;

        auto pt = rec2020ToAP0D65Double({r, g, b});
        const double minPt = std::min({pt[0], pt[1], pt[2]});
        if (minPt < 0.0) {
            double share = 1.0;
            for (int c = 0; c < 3; ++c) {
                if (pt[c] < 0.0) share = std::min(share, lum / (lum - pt[c]));
            }
            for (int c = 0; c < 3; ++c) pt[c] = std::max(lum + share * (pt[c] - lum), 0.0);
        }
        uint32_t face = 0u;
        if (pt[1] > pt[face]) face = 1u;
        if (pt[2] > pt[face]) face = 2u;
        const double peak = pt[face];
        if (peak <= 1e-12) return spec;

        const uint32_t F = dimension_;
        const double ext = static_cast<double>(F - 1u);
        const double fu = std::clamp(pt[(face + 1u) % 3u] / peak, 0.0, 1.0) * ext;
        const double fv = std::clamp(pt[(face + 2u) % 3u] / peak, 0.0, 1.0) * ext;
        const uint32_t iu = std::min(static_cast<uint32_t>(fu), F - 2u);
        const uint32_t iv = std::min(static_cast<uint32_t>(fv), F - 2u);
        double wu[4], wv[4];
        catmullWeights(fu - static_cast<double>(iu), wu);
        catmullWeights(fv - static_cast<double>(iv), wv);

        auto clampIdx = [F](int idx) noexcept -> uint32_t {
            return static_cast<uint32_t>(std::clamp(idx, 0, static_cast<int>(F) - 1));
        };
        uint32_t us[4] = {clampIdx(int(iu) - 1), iu, clampIdx(int(iu) + 1), clampIdx(int(iu) + 2)};
        uint32_t vs[4] = {clampIdx(int(iv) - 1), iv, clampIdx(int(iv) + 1), clampIdx(int(iv) + 2)};

        double lim = 0.0;
        for (int kv = 0; kv < 4; ++kv) {
            double row = 0.0;
            for (int ku = 0; ku < 4; ++ku) {
                row += wu[ku] * static_cast<double>(ceiling_[(static_cast<size_t>(face) * F + vs[kv]) * F + us[ku]]);
            }
            lim += wv[kv] * row;
        }
        lim = std::max(lim, 0.0);

        double yPassFrac = 0.0, passiveShare = 0.0;
        softPassiveFraction(lum, lim, static_cast<double>(ceil_soft_band_), yPassFrac, passiveShare);
        const double passivePeak = (passiveShare * lum) * (peak / lum);
        const double excessPeak  = ((1.0 - passiveShare) * lum) * (peak / lum);

        if (passiveShare > 0.0) {
            const uint32_t P = albedo_dimension_ - 1u;
            const double spos = std::sqrt(std::clamp(yPassFrac, 0.0, 1.0)) * static_cast<double>(P - 1u);
            const uint32_t si = std::min(static_cast<uint32_t>(spos), P - 2u);
            const double ts = spos - static_cast<double>(si);

            std::vector<double> alphaInterp(null_rank_, 0.0);
            for (int kv = 0; kv < 4; ++kv) {
                for (int ku = 0; ku < 4; ++ku) {
                    const double w = wv[kv] * wu[ku];
                    const size_t idx0 = (((static_cast<size_t>(face) * P + si) * F + vs[kv]) * F + us[ku]) * null_rank_;
                    const size_t idx1 = idx0 + static_cast<size_t>(F) * F * null_rank_;
                    for (uint32_t k = 0; k < null_rank_; ++k) {
                        alphaInterp[k] += w * ((1.0 - ts) * static_cast<double>(alpha_[idx0 + k])
                                             + ts         * static_cast<double>(alpha_[idx1 + k]));
                    }
                }
            }
            const double invPeak = 1.0 / peak;
            const double rf = r * invPeak, gf = g * invPeak, bf = b * invPeak;
            const double yf = lum * invPeak;
            const double tr = rf - yf, tg = gf - yf, tb = bf - yf;
            for (size_t band = 0; band < kSpectralBands; ++band) {
                double val = yf
                           + tr * static_cast<double>(fundamental_[band])
                           + tg * static_cast<double>(fundamental_[kSpectralBands + band])
                           + tb * static_cast<double>(fundamental_[2u * kSpectralBands + band]);
                for (uint32_t k = 0; k < null_rank_; ++k) {
                    val += alphaInterp[k] * static_cast<double>(psi_[static_cast<size_t>(k) * kSpectralBands + band]);
                }
                spec[band] = static_cast<float>(std::max(val, 0.0) * passivePeak);
            }
        }
        if (excessPeak > 0.0) {
            // Valid-only bilinear interpolation for emission parameters (avoids NO_LIGHT = -1e30 sentinel blowups)
            const double tu = fu - static_cast<double>(iu);
            const double tv = fv - static_cast<double>(iv);
            const uint32_t bu[2] = {iu, std::min(iu + 1u, F - 1u)};
            const uint32_t bv[2] = {iv, std::min(iv + 1u, F - 1u)};
            const double bwu[2] = {1.0 - tu, tu};
            const double bwv[2] = {1.0 - tv, tv};
            double em[3] = {0.0, 0.0, 0.0};
            double wSum = 0.0;
            for (int kv = 0; kv < 2; ++kv) {
                for (int ku = 0; ku < 2; ++ku) {
                    const size_t eIdx = ((static_cast<size_t>(face) * F + bv[kv]) * F + bu[ku]) * 3u;
                    const double logk = static_cast<double>(emission_[eIdx + 2u]);
                    if (logk <= -1e10) continue;
                    const double w = bwv[kv] * bwu[ku];
                    wSum += w;
                    em[0] += w * static_cast<double>(emission_[eIdx + 0u]);
                    em[1] += w * static_cast<double>(emission_[eIdx + 1u]);
                    em[2] += w * logk;
                }
            }
            if (wSum <= 1e-12) {
                // Fallback to nearest valid node in the 4x4 stencil
                double bestD2 = 1e30;
                for (int kv = 0; kv < 4; ++kv) {
                    for (int ku = 0; ku < 4; ++ku) {
                        const size_t eIdx = ((static_cast<size_t>(face) * F + vs[kv]) * F + us[ku]) * 3u;
                        const double logk = static_cast<double>(emission_[eIdx + 2u]);
                        if (logk <= -1e10) continue;
                        const double du = static_cast<double>(us[ku]) - fu;
                        const double dv = static_cast<double>(vs[kv]) - fv;
                        const double d2 = du * du + dv * dv;
                        if (d2 < bestD2) {
                            bestD2 = d2;
                            em[0] = static_cast<double>(emission_[eIdx + 0u]);
                            em[1] = static_cast<double>(emission_[eIdx + 1u]);
                            em[2] = logk;
                            wSum = 1.0;
                        }
                    }
                }
            }
            if (wSum > 1e-12) {
                const double invW = 1.0 / wSum;
                em[0] *= invW; em[1] *= invW; em[2] *= invW;
                for (size_t band = 0; band < kSpectralBands; ++band) {
                    const double ex = std::clamp(em[0] * static_cast<double>(locus_[band])
                                               + em[1] * static_cast<double>(locus_[kSpectralBands + band])
                                               + em[2], -80.0, 80.0);
                    spec[band] += static_cast<float>(std::exp(ex) * excessPeak);
                }
            }
        }
        return spec;
    }

    // Legacy RPR1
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

void ReflectancePriorRPR1::evalDomainExposureTable3D(uint32_t out_grid_n,
                                                     const std::array<Spectrum81, 3>& film_sens,
                                                     const Spectrum81& scene_illum,
                                                     const Spectrum81& ref_illum,
                                                     float* out_rgba4,
                                                     const Spectrum81* lens_filter) const noexcept
{
    if (!out_rgba4 || !isRPR3() || out_grid_n < 2u || dimension_ < 2u) return;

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

    std::array<std::array<double, kSpectralBands>, 3> weightedSens{};
    for (size_t i = 0; i < kSpectralBands; ++i) {
        const double sLight = filteredLight(scene_illum, lens_filter, i) / sceneY;
        for (int c = 0; c < 3; ++c) {
            weightedSens[c][i] = (sLight * static_cast<double>(film_sens[c][i])) / refDenom[c];
        }
    }

    const uint32_t F = dimension_;
    const uint32_t S = albedo_dimension_;
    const uint32_t P = S - 1u;
    const uint32_t R = null_rank_;
    const double invF1 = 1.0 / static_cast<double>(F - 1u);

    // 1. Evaluate exact 81-band exposures on the native F x F RPR3 grid
    std::array<std::vector<uint8_t>, 3> hasLight;
    std::array<std::vector<uint8_t>, 3> hasPass;
    std::array<std::vector<std::array<double, 3>>, 3> lgtGrid;
    std::array<std::vector<std::array<double, 1>>, 3> ceilGrid;
    std::vector<std::array<std::vector<std::array<double, 3>>, 3>> passGrids(P);

    for (int f = 0; f < 3; ++f) {
        const size_t nNodes = static_cast<size_t>(F) * F;
        hasLight[f].assign(nNodes, 0u);
        hasPass[f].assign(nNodes, 0u);
        lgtGrid[f].assign(nNodes, {0.0, 0.0, 0.0});
        ceilGrid[f].assign(nNodes, {0.0});
        for (uint32_t si = 0; si < P; ++si) {
            passGrids[si][f].assign(nNodes, {0.0, 0.0, 0.0});
        }
    }

    auto evalFaceRow = [&](size_t rowIdx) noexcept {
        const uint32_t face = static_cast<uint32_t>(rowIdx / F);
        const uint32_t iv   = static_cast<uint32_t>(rowIdx % F);
        const double v = static_cast<double>(iv) * invF1;
        double baseSpec[kSpectralBands];

        for (uint32_t iu = 0; iu < F; ++iu) {
            const double u = static_cast<double>(iu) * invF1;
            std::array<double, 3> pt{0.0, 0.0, 0.0};
            pt[face] = 1.0;
            pt[(face + 1u) % 3u] = u;
            pt[(face + 2u) % 3u] = v;

            const auto rgb = ap0D65ToRec2020(pt);
            const double yFace = 0.2627002 * rgb[0] + 0.6779981 * rgb[1] + 0.0593017 * rgb[2];
            const size_t node = static_cast<size_t>(iv) * F + iu;
            const size_t gNode = static_cast<size_t>(face) * F * F + node;
            const double lim = static_cast<double>(ceiling_[gNode]);
            ceilGrid[face][node] = {lim};

            if (!(yFace > 1e-6)) continue;
            hasLight[face][node] = 1u;

            // Emission exposure
            const float* em = emission_.data() + gNode * 3u;
            std::array<double, 3> le{0.0, 0.0, 0.0};
            const double tr = rgb[0] - yFace, tg = rgb[1] - yFace, tb = rgb[2] - yFace;
            for (size_t b = 0; b < kSpectralBands; ++b) {
                baseSpec[b] = yFace
                            + tr * static_cast<double>(fundamental_[b])
                            + tg * static_cast<double>(fundamental_[kSpectralBands + b])
                            + tb * static_cast<double>(fundamental_[2u * kSpectralBands + b]);
                const double ex = std::clamp(static_cast<double>(em[0]) * static_cast<double>(locus_[b])
                                           + static_cast<double>(em[1]) * static_cast<double>(locus_[kSpectralBands + b])
                                           + static_cast<double>(em[2]), -80.0, 80.0);
                const double hVal = std::exp(ex);
                le[0] += hVal * weightedSens[0][b];
                le[1] += hVal * weightedSens[1][b];
                le[2] += hVal * weightedSens[2][b];
            }
            lgtGrid[face][node] = le;

            if (lim > 1e-6) {
                hasPass[face][node] = 1u;
                for (uint32_t si = 0; si < P; ++si) {
                    const size_t aOff = (((static_cast<size_t>(face) * P + si) * F + iv) * F + iu) * R;
                    const float* aPtr = alpha_.data() + aOff;
                    std::array<double, 3> pe{0.0, 0.0, 0.0};
                    for (size_t b = 0; b < kSpectralBands; ++b) {
                        double sVal = baseSpec[b];
                        for (uint32_t k = 0; k < R; ++k) {
                            sVal += static_cast<double>(aPtr[k])
                                  * static_cast<double>(psi_[static_cast<size_t>(k) * kSpectralBands + b]);
                        }
                        if (sVal > 0.0) {
                            pe[0] += sVal * weightedSens[0][b];
                            pe[1] += sVal * weightedSens[1][b];
                            pe[2] += sVal * weightedSens[2][b];
                        }
                    }
                    passGrids[si][face][node] = pe;
                }
            }
        }
    };

    const size_t totalRows = static_cast<size_t>(3u) * F;
#if defined(__APPLE__)
    struct Ctx { decltype(evalFaceRow)* fn; };
    Ctx ctx{&evalFaceRow};
    dispatch_apply_f(totalRows, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), &ctx,
                     [](void* p, size_t i) { (*static_cast<Ctx*>(p)->fn)(i); });
#else
    for (size_t i = 0; i < totalRows; ++i) evalFaceRow(i);
#endif

    // 2. Smoothly fill dark / outside-MacAdam corners on native F x F grid and take log for positivity-preserving cubic upsampling
    constexpr double kEps = 1e-12;
    for (int f = 0; f < 3; ++f) {
        fillNearestValid2D(F, hasLight[f], lgtGrid[f]);
        for (auto& v : lgtGrid[f]) {
            for (int c = 0; c < 3; ++c) v[c] = std::log(std::max(v[c], kEps));
        }
        for (uint32_t si = 0; si < P; ++si) {
            fillNearestValid2D(F, hasPass[f], passGrids[si][f]);
            for (auto& v : passGrids[si][f]) {
                for (int c = 0; c < 3; ++c) v[c] = std::log(std::max(v[c], kEps));
            }
        }
    }

    // 3. Cross-seam Catmull-Rom bicubic upsampling to out_grid_n x out_grid_n
    std::array<std::vector<std::array<double, 1>>, 3> ceilUp;
    upsampleCrossSeamCatmull<1>(F, out_grid_n, false, ceilGrid, ceilUp);

    std::array<std::vector<std::array<double, 3>>, 3> lgtUp;
    upsampleCrossSeamCatmull<3>(F, out_grid_n, true, lgtGrid, lgtUp);

    // Write emission slice P (z = face * S + P)
    const size_t slicePixels = static_cast<size_t>(out_grid_n) * out_grid_n;
    for (uint32_t face = 0; face < 3u; ++face) {
        const size_t z = static_cast<size_t>(face) * S + P;
        float* dst = out_rgba4 + z * slicePixels * 4u;
        for (size_t i = 0; i < slicePixels; ++i) {
            const float lim = static_cast<float>(std::max(ceilUp[face][i][0], 0.0));
            dst[i * 4u + 0u] = static_cast<float>(std::exp(lgtUp[face][i][0]));
            dst[i * 4u + 1u] = static_cast<float>(std::exp(lgtUp[face][i][1]));
            dst[i * 4u + 2u] = static_cast<float>(std::exp(lgtUp[face][i][2]));
            dst[i * 4u + 3u] = lim;
        }
    }

    // Upsample & write passive slices 0..P-1 in parallel across slices
    auto processSlice = [&](size_t si) noexcept {
        std::array<std::vector<std::array<double, 3>>, 3> pUp;
        upsampleCrossSeamCatmull<3>(F, out_grid_n, true, passGrids[si], pUp);
        for (uint32_t face = 0; face < 3u; ++face) {
            const size_t z = static_cast<size_t>(face) * S + si;
            float* dst = out_rgba4 + z * slicePixels * 4u;
            for (size_t i = 0; i < slicePixels; ++i) {
                const float lim = static_cast<float>(std::max(ceilUp[face][i][0], 0.0));
                dst[i * 4u + 0u] = static_cast<float>(std::exp(pUp[face][i][0]));
                dst[i * 4u + 1u] = static_cast<float>(std::exp(pUp[face][i][1]));
                dst[i * 4u + 2u] = static_cast<float>(std::exp(pUp[face][i][2]));
                dst[i * 4u + 3u] = lim;
            }
        }
    };
#if defined(__APPLE__)
    struct SliceCtx { decltype(processSlice)* fn; };
    SliceCtx sctx{&processSlice};
    dispatch_apply_f(P, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), &sctx,
                     [](void* p, size_t i) { (*static_cast<SliceCtx*>(p)->fn)(i); });
#else
    for (size_t si = 0; si < P; ++si) processSlice(si);
#endif
}

std::array<float, 3> ReflectancePriorRPR1::sampleExposureTable3D(const float* table_rgba4,
                                                                 uint32_t grid_n,
                                                                 uint32_t albedo_dim,
                                                                 float ceil_soft_band,
                                                                 const std::array<float, 3>& linear_rec2020,
                                                                 float gain) noexcept
{
    if (!table_rgba4 || grid_n < 2u || albedo_dim < 3u) return {0.0f, 0.0f, 0.0f};
    const double r = static_cast<double>(linear_rec2020[0]);
    const double g = static_cast<double>(linear_rec2020[1]);
    const double b = static_cast<double>(linear_rec2020[2]);
    const double y = 0.2627002120 * r + 0.6779980715 * g + 0.0593017165 * b;
    if (!(y > 0.0)) return {0.0f, 0.0f, 0.0f};

    auto d = rec2020ToAP0D65Double({r, g, b});
    if (d[0] < 0.0 || d[1] < 0.0 || d[2] < 0.0) {
        const double tr = (d[0] < 0.0) ? (y / (y - d[0])) : 1.0;
        const double tg = (d[1] < 0.0) ? (y / (y - d[1])) : 1.0;
        const double tb = (d[2] < 0.0) ? (y / (y - d[2])) : 1.0;
        const double sw = std::min({tr, tg, tb});
        d = {
            std::max(y + sw * (d[0] - y), 0.0),
            std::max(y + sw * (d[1] - y), 0.0),
            std::max(y + sw * (d[2] - y), 0.0)
        };
    }
    uint32_t face = 0u;
    if (d[1] >= d[face]) face = 1u;
    if (d[2] >= d[face]) face = 2u;
    const double peak = d[face];
    if (peak <= 1e-12) return {0.0f, 0.0f, 0.0f};

    const double u = std::clamp(d[(face + 1u) % 3u] / peak, 0.0, 1.0);
    const double v = std::clamp(d[(face + 2u) % 3u] / peak, 0.0, 1.0);
    const double fu = u * static_cast<double>(grid_n - 1u);
    const double fv = v * static_cast<double>(grid_n - 1u);
    const uint32_t iu = std::min(static_cast<uint32_t>(fu), grid_n - 2u);
    const uint32_t iv = std::min(static_cast<uint32_t>(fv), grid_n - 2u);
    const double tu = fu - static_cast<double>(iu);
    const double tv = fv - static_cast<double>(iv);

    const uint32_t S = albedo_dim;
    const uint32_t P = S - 1u;
    const size_t sliceStride = static_cast<size_t>(grid_n) * grid_n * 4u;

    auto bil = [&](uint32_t s_idx) noexcept -> std::array<double, 4> {
        const float* base = table_rgba4 + (static_cast<size_t>(face) * S + s_idx) * sliceStride;
        const float* c00 = base + (static_cast<size_t>(iv) * grid_n + iu) * 4u;
        const float* c10 = c00 + 4u;
        const float* c01 = c00 + static_cast<size_t>(grid_n) * 4u;
        const float* c11 = c01 + 4u;
        std::array<double, 4> res{};
        for (int k = 0; k < 4; ++k) {
            const double lo = (1.0 - tu) * c00[k] + tu * c10[k];
            const double hi = (1.0 - tu) * c01[k] + tu * c11[k];
            res[k] = (1.0 - tv) * lo + tv * hi;
        }
        return res;
    };

    const auto emisCeil = bil(P);
    const double lim = std::max(emisCeil[3], 0.0);
    double yPassFrac = 0.0, passiveShare = 0.0;
    softPassiveFraction(y, lim, static_cast<double>(ceil_soft_band), yPassFrac, passiveShare);

    std::array<double, 3> unit{emisCeil[0], emisCeil[1], emisCeil[2]};
    if (passiveShare > 0.0) {
        const double spos = std::sqrt(std::clamp(yPassFrac, 0.0, 1.0)) * static_cast<double>(P - 1u);
        const uint32_t si = std::min(static_cast<uint32_t>(spos), P - 2u);
        const double ts = spos - static_cast<double>(si);
        const auto p0 = bil(si);
        const auto p1 = bil(si + 1u);
        for (int c = 0; c < 3; ++c) {
            const double ep = (1.0 - ts) * p0[c] + ts * p1[c];
            unit[c] = passiveShare * ep + (1.0 - passiveShare) * emisCeil[c];
        }
    }
    const double scale = peak * static_cast<double>(gain);
    return {
        static_cast<float>(std::max(unit[0], 0.0) * scale),
        static_cast<float>(std::max(unit[1], 0.0) * scale),
        static_cast<float>(std::max(unit[2], 0.0) * scale)
    };
}

std::array<float, 3> ReflectancePriorRPR1::evalDomainExposure(const std::array<float, 3>& ap0_unit,
                                                              const std::array<Spectrum81, 3>& film_sens,
                                                              const Spectrum81& scene_illum,
                                                              const Spectrum81& ref_illum,
                                                              float projection_margin,
                                                              const Spectrum81* lens_filter) const noexcept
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

    if (isRPR3()) {
        // Evaluate at mid-grey luminance scaling for single-point callers
        const auto rgbD = ap0D65ToRec2020({static_cast<double>(ap0_unit[0]),
                                           static_cast<double>(ap0_unit[1]),
                                           static_cast<double>(ap0_unit[2])});
        const double yFace = 0.2627002 * rgbD[0] + 0.6779981 * rgbD[1] + 0.0593017 * rgbD[2];
        if (yFace <= 1e-6) return {0.0f, 0.0f, 0.0f};
        const double s = 0.18 / yFace;
        const Spectrum81 refl = evalReflectance({
            static_cast<float>(rgbD[0] * s),
            static_cast<float>(rgbD[1] * s),
            static_cast<float>(rgbD[2] * s)
        });
        std::array<double, 3> acc{0.0, 0.0, 0.0};
        for (size_t i = 0; i < kSpectralBands; ++i) {
            const double w = (static_cast<double>(refl[i]) / s) * (filteredLight(scene_illum, lens_filter, i) / sceneY);
            acc[0] += w * static_cast<double>(film_sens[0][i]);
            acc[1] += w * static_cast<double>(film_sens[1][i]);
            acc[2] += w * static_cast<double>(film_sens[2][i]);
        }
        return {
            static_cast<float>(std::max(acc[0] / refDenom[0], 0.0)),
            static_cast<float>(std::max(acc[1] / refDenom[1], 0.0)),
            static_cast<float>(std::max(acc[2] / refDenom[2], 0.0))
        };
    }

    auto anchoredExposure = [&](const std::array<float, 3>& c) -> std::array<float, 3> {
        const float p = std::max({c[0], c[1], c[2]});
        if (p <= 0.0f) return {0.0f, 0.0f, 0.0f};
        const float rad = p / anchor_;
        const Spectrum81 refl = evalReflectance({c[0] / rad, c[1] / rad, c[2] / rad});
        std::array<double, 3> acc{0.0, 0.0, 0.0};
        for (size_t i = 0; i < kSpectralBands; ++i) {
            const double w = static_cast<double>(refl[i]) * (filteredLight(scene_illum, lens_filter, i) / sceneY);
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

    const double target     = static_cast<double>(lum);
    const double lowerPower = (1.0 - hit.upper_share) * target / std::max(static_cast<double>(yBar[hit.lower_band]), 1e-12)
        * filterAt(lens_filter, hit.lower_band);
    const double upperPower = hit.upper_share * target / std::max(static_cast<double>(yBar[hit.upper_band]), 1e-12)
        * filterAt(lens_filter, hit.upper_band);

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
                                                   float* out_rgba4,
                                                   const Spectrum81* lens_filter) const noexcept
{
    if (!out_rgba4 || grid_n < 2u || dimension_ < 2u) return;

    if (isRPR3()) {
        // Legacy 2D fallback caller on an RPR3 table: evaluate mid-grey exposure at every AP0 cube node.
        std::vector<float> tmp3d(static_cast<size_t>(3u) * albedo_dimension_ * grid_n * grid_n * 4u);
        evalDomainExposureTable3D(grid_n, film_sens, scene_illum, ref_illum, tmp3d.data(), lens_filter);
        const float invN1 = 1.0f / static_cast<float>(grid_n - 1u);
        for (uint32_t face = 0; face < 3u; ++face) {
            for (uint32_t y = 0; y < grid_n; ++y) {
                const float v = static_cast<float>(y) * invN1;
                for (uint32_t x = 0; x < grid_n; ++x) {
                    const float u = static_cast<float>(x) * invN1;
                    std::array<double, 3> ap0{0.0, 0.0, 0.0};
                    if (face == 0u)      ap0 = {1.0, u, v};
                    else if (face == 1u) ap0 = {u, 1.0, v};
                    else                 ap0 = {u, v, 1.0};
                    const auto rgb = ap0D65ToRec2020(ap0);
                    const double yf = 0.2627002 * rgb[0] + 0.6779981 * rgb[1] + 0.0593017 * rgb[2];
                    std::array<float, 3> res{0.0f, 0.0f, 0.0f};
                    if (yf > 1e-6) {
                        const double sc = 0.18 / yf;
                        res = sampleExposureTable3D(
                            tmp3d.data(), grid_n, albedo_dimension_, ceil_soft_band_,
                            {static_cast<float>(rgb[0] * sc), static_cast<float>(rgb[1] * sc), static_cast<float>(rgb[2] * sc)},
                            static_cast<float>(1.0 / sc));
                    }
                    const size_t idx = ((static_cast<size_t>(face) * grid_n + y) * grid_n + x) * 4u;
                    out_rgba4[idx]     = res[0];
                    out_rgba4[idx + 1] = res[1];
                    out_rgba4[idx + 2] = res[2];
                    out_rgba4[idx + 3] = 1.0f;
                }
            }
        }
        return;
    }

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

    std::array<std::array<float, kSpectralBands>, 3> weightedSens{};
    for (size_t i = 0; i < kSpectralBands; ++i) {
        const double sLight = filteredLight(scene_illum, lens_filter, i) / sceneY;
        for (int c = 0; c < 3; ++c) {
            weightedSens[c][i] = static_cast<float>((sLight * static_cast<double>(film_sens[c][i])) / refDenom[c]);
        }
    }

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
                                const double lowerPower = (1.0 - hit.upper_share) * target / std::max(static_cast<double>(yBar[hit.lower_band]), 1e-12)
                                    * filterAt(lens_filter, hit.lower_band);
                                const double upperPower = hit.upper_share * target / std::max(static_cast<double>(yBar[hit.upper_band]), 1e-12)
                                    * filterAt(lens_filter, hit.upper_band);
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
