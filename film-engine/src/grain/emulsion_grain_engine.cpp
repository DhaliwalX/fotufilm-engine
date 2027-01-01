#include "film/grain/emulsion_grain_engine.hpp"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstring>
#include <iostream>
#include <vector>

namespace film::grain {

namespace {

constexpr float kLn10f       = 2.30258509299f;
constexpr float kSqrt2f      = 1.41421356237f;
constexpr float kSqrt2OverPi = 0.79788456080f; // sqrt(2 / pi)
constexpr float kMaxApMM     = 0.128f;         // 128 um max direct convolution aperture (finer than tile/3)
constexpr float kThumbnailFootUm = 64.0f;      // A 35 mm frame under about 560 px across
// Combined periodic DC removal correction 1/sqrt(1 - A_48/A_tile) and dual-strata curved
// Voronoi hex-seam decorrelation across correlated multi-micron dye/silver clouds & Cox clumping.
constexpr float kPeriodicAndHex48Factor = 0.9935f;

struct alignas(16) Float4 {
    float x = 0.0f, y = 0.0f, z = 0.0f, w = 0.0f;
};
static_assert(sizeof(Float4) == 16);

struct alignas(16) EmulsionDepositParamsGPU {
    uint32_t tile_side      = kEmulsionTileSide;
    uint32_t cells          = 32u;
    uint32_t record_index   = 0u;
    uint32_t sublayer_index = 0u;
    uint32_t level_a        = 0u;
    uint32_t level_b        = 1u;
    uint32_t use_continuous = 0u;
    uint32_t seed           = 0x517CC1B7u;
    float    cell_size_texels = 16.0f;
    float    edge           = 1.0f;
    float    mean_per_texel = 0.0f;
    float    mottle_amp     = 0.0f;
    float    mottle_cycles  = 8.0f;
    float    nucleation_spread_tex = 0.0f;
    float    mass_scale_a   = 1.0f;
    float    mass_scale_b   = 1.0f;
    float    thresholds[8][4] = {};
    float    fractions[4][4]  = {};
};
static_assert(sizeof(EmulsionDepositParamsGPU) == 256);

struct alignas(16) EmulsionFftParamsGPU {
    uint32_t mode           = 0u;
    uint32_t accumulate     = 0u;
    float    decay_mm       = 0.0012f;
    float    texel_mm       = kEmulsionTexelMM;
    float    capacity       = 1.0f;
    float    aperture_d_mm  = 0.048f;
    float    hex_spacing_mm = kEmulsionHexSpacingMM;
    float    decay_mm_b     = 0.0012f;
};
static_assert(sizeof(EmulsionFftParamsGPU) == 32);

struct alignas(16) EmulsionSilverSublayerParamsGPU {
    uint32_t active              = 0u;
    uint32_t cells               = 32u;
    float    cell_size_texels    = 16.0f;
    float    sigma_texels        = 1.0f;
    float    edge                = 12.0f;
    float    capacity            = 1.35f;
    float    ecc_max             = 1.3f;
    float    frac_a              = 0.0f;
    float    frac_b              = 0.0f;
    float    lobe_offset_texels  = 0.0f;
    float    pad1                = 0.0f;
    float    pad2                = 0.0f;
    float    thresholds[8][4]    = {};
};
static_assert(sizeof(EmulsionSilverSublayerParamsGPU) == 176);

struct alignas(16) EmulsionSilverParamsGPU {
    uint32_t tile_side     = kEmulsionTileSide;
    uint32_t record_index  = 0u;
    uint32_t seed          = 0x517CC1B7u;
    float    mottle_amp    = 0.0f;
    float    mottle_cycles = 8.0f;
    float    shared_cap    = 1.35f;
    float    pad1          = 0.0f;
    float    pad2          = 0.0f;
    EmulsionSilverSublayerParamsGPU sub[4]{};
};
static_assert(sizeof(EmulsionSilverParamsGPU) == 736);

struct alignas(16) EmulsionPackParamsGPU {
    uint32_t tile_side     = kEmulsionTileSide;
    uint32_t level_a       = 0u;
    uint32_t level_b       = 1u;
    uint32_t is_mono       = 0u;
    uint32_t has_silver_w  = 0u;
    uint32_t src0_is_trans = 0u;
    uint32_t pad0          = 0u;
    uint32_t pad1          = 0u;
};
static_assert(sizeof(EmulsionPackParamsGPU) == 32);

struct alignas(16) EmulsionApertureParamsGPU {
    uint32_t in_w   = kEmulsionTileSide;
    uint32_t in_h   = kEmulsionTileSide;
    uint32_t out_w  = 256u;
    uint32_t out_h  = 512u;
    uint32_t levels = kEmulsionLevels;
    uint32_t dir    = 0u;
    uint32_t stride = 2u;
    int32_t  radius = 8;
};
static_assert(sizeof(EmulsionApertureParamsGPU) == 32);

struct alignas(16) EmulsionPitchStatsParamsGPU {
    uint32_t side   = 256u;
    uint32_t levels = kEmulsionLevels;
    uint32_t pad0   = 0u;
    uint32_t pad1   = 0u;
};
static_assert(sizeof(EmulsionPitchStatsParamsGPU) == 16);

struct alignas(16) EmulsionNormParamsGPU {
    uint32_t side   = 256u;
    uint32_t levels = kEmulsionLevels;
    uint32_t pad0   = 0u;
    uint32_t pad1   = 0u;
};
static_assert(sizeof(EmulsionNormParamsGPU) == 16);

inline uint64_t fnvMix64(uint64_t h, uint64_t v) noexcept {
    h ^= v;
    h *= 1099511628211ull;
    return h;
}

inline uint64_t hashFloatBits(uint64_t h, float v) noexcept {
    uint32_t bits = 0u;
    const float clean = (v == 0.0f) ? 0.0f : v;
    std::memcpy(&bits, &clean, sizeof(bits));
    return fnvMix64(h, bits);
}

inline uint64_t hashString(uint64_t h, const std::string& s) noexcept {
    for (unsigned char ch : s) h = fnvMix64(h, ch);
    return fnvMix64(h, 0xFFull);
}

// Antiderivative G(t) of erf(t / (sqrt(2) * sigma)) for exact machine-precision Box(W) * Gaussian(sigma)
// integration over any fine texel bin [a, b], with zero singularity at sigma -> 0!
inline double boxGaussAntideriv(double t, double sigma) noexcept {
    if (sigma <= 1e-9) {
        return std::abs(t);
    }
    const double u = t / (static_cast<double>(kSqrt2f) * sigma);
    return t * std::erf(u) + static_cast<double>(kSqrt2OverPi) * sigma * std::exp(-u * u);
}

// Exact integral of (Box_W * Gaussian_sigma)(x) over interval [a, b] (all in um).
inline double integrateBoxGaussBin(double a, double b, double width_um, double sigma_um) noexcept {
    const double w = std::max(width_um, 1e-4);
    const double hw = 0.5 * w;
    const double val = (boxGaussAntideriv(b + hw, sigma_um)
                      - boxGaussAntideriv(a + hw, sigma_um)
                      - boxGaussAntideriv(b - hw, sigma_um)
                      + boxGaussAntideriv(a - hw, sigma_um)) / (2.0 * w);
    return std::max(val, 0.0);
}

// Build separable 1D per-channel optical pixel aperture kernel (R, G, B, Silver) in fine texel units (0.75 um).
// Exact zero-phase-shift centering for stride in {1, 2, 4}: output texel `tid` center lies at
// fine-texel coordinate `tid * stride + 0.5 * stride`, so source texel `tid * stride + k` (center `+ k + 0.5`)
// has signed displacement delta(k) = (k - 0.5 * (stride - 1)) * h_fine_um!
void buildSeparableApertureKernel(float foot_um,
                                  uint32_t stride,
                                  float grain_softness,
                                  bool is_mono,
                                  bool is_reversal,
                                  int32_t& out_radius,
                                  std::vector<Float4>& out_weights) {
    constexpr double h_um = static_cast<double>(kEmulsionTexelMM) * 1000.0; // 0.75 um
    const double w_um = std::clamp(static_cast<double>(foot_um), 0.75, static_cast<double>(kMaxApMM) * 1000.0);
    const double soft = std::clamp(static_cast<double>(grain_softness), 0.0, 3.0);

    // Physical optical transfer of reading a finite-thickness photographic emulsion onto pixels of pitch w_um:
    //   sigma_opt(c) = soft * sqrt(sigma_film(c)^2 + (c_aa * w_um)^2)
    // - sigma_film models lens diffraction, finite emulsion depth-of-focus (~15-22 um multilayer tri-pack
    //   thickness), and gelatin surface-relief/diffuse scatter (Green focus plane < Red bottom layer < Blue top).
    // - c_aa * w_um models the resolution-matched optical scanner/enlarger reconstruction spot so 4K and 1080p
    //   renders maintain organic multi-pixel grain continuity instead of collapsing into Nyquist pixel static.
    // - When grain_softness == 0.0, sigma_opt == 0.0 identically (exact geometric Box(w_um)).
    const double mono_sigma_um = (soft > 1e-5)
        ? std::min(soft * std::hypot(1.36, 0.28 * w_um), 11.0 * soft)
        : 0.0;
    const double color_g_um = (soft > 1e-5)
        ? (is_reversal
            ? std::min(soft * std::hypot(1.42, 0.29 * w_um), 12.0 * soft)
            : std::min(soft * std::hypot(1.36, 0.30 * w_um), 13.0 * soft))
        : 0.0;
    const double red_sigma_um  = is_mono ? mono_sigma_um : (color_g_um * (is_reversal ? 1.06 : 1.08));
    const double grn_sigma_um  = is_mono ? mono_sigma_um : color_g_um;
    const double blu_sigma_um  = is_mono ? mono_sigma_um : (color_g_um * (is_reversal ? 1.12 : 1.14));

    const std::array<double, 4> sig_um = {
        red_sigma_um,
        grn_sigma_um,
        blu_sigma_um,
        mono_sigma_um,
    };

    const double maxSig = std::max({red_sigma_um, grn_sigma_um, blu_sigma_um, mono_sigma_um});
    const double halfSupportTex = (0.5 * w_um + 3.2 * maxSig) / h_um + 0.5 * static_cast<double>(stride) + 1.0;
    const int32_t rad = std::clamp(static_cast<int32_t>(std::ceil(halfSupportTex)), 1, 200);
    out_radius = rad;
    out_weights.assign(static_cast<size_t>(2 * rad + 1), Float4{});

    const double centerShift = 0.5 * static_cast<double>(stride - 1u);
    std::array<double, 4> sums = {0.0, 0.0, 0.0, 0.0};
    for (int32_t k = -rad; k <= rad; ++k) {
        const double dTex = static_cast<double>(k) - centerShift;
        const double a_um = (dTex - 0.5) * h_um;
        const double b_um = (dTex + 0.5) * h_um;
        double w[4] = {};
        for (int c = 0; c < 4; ++c) {
            w[c] = integrateBoxGaussBin(a_um, b_um, w_um, sig_um[c]);
            sums[c] += w[c];
        }
        out_weights[static_cast<size_t>(k + rad)] = Float4{
            static_cast<float>(w[0]),
            static_cast<float>(w[1]),
            static_cast<float>(w[2]),
            static_cast<float>(w[3]),
        };
    }

    for (auto& tap : out_weights) {
        tap.x = (sums[0] > 1e-12) ? static_cast<float>(tap.x / sums[0]) : 0.0f;
        tap.y = (sums[1] > 1e-12) ? static_cast<float>(tap.y / sums[1]) : 0.0f;
        tap.z = (sums[2] > 1e-12) ? static_cast<float>(tap.z / sums[2]) : 0.0f;
        tap.w = (sums[3] > 1e-12) ? static_cast<float>(tap.w / sums[3]) : 0.0f;
    }
}

void fillSilverParams(const EmulsionRecord& rec,
                      uint32_t record_index,
                      uint32_t level_a,
                      uint32_t level_b,
                      uint32_t seed,
                      float mottle_amp,
                      float mottle_cycles,
                      EmulsionSilverParamsGPU& out) noexcept {
    out = EmulsionSilverParamsGPU{};
    out.tile_side     = kEmulsionTileSide;
    out.record_index  = record_index;
    out.seed          = seed;
    out.mottle_amp    = mottle_amp;
    out.mottle_cycles = mottle_cycles;
    out.shared_cap    = std::clamp(0.60f * rec.d_max, 1.05f, 1.45f);
    for (uint32_t b = 0; b < kEmulsionSublayers; ++b) {
        const auto& s = rec.sublayers[b];
        auto& dst = out.sub[b];
        dst.active             = s.active ? 1u : 0u;
        dst.cells              = std::max(s.cells, 1u);
        dst.cell_size_texels   = static_cast<float>(kEmulsionTileSide) / static_cast<float>(dst.cells);
        dst.sigma_texels       = s.decay_or_sigma_mm / kEmulsionTexelMM;
        dst.edge               = s.edge;
        dst.capacity           = s.capacity;
        dst.ecc_max            = s.eccentricity_max;
        dst.frac_a             = s.forming_fractions[level_a];
        dst.frac_b             = s.forming_fractions[level_b];
        dst.lobe_offset_texels = s.lobe_offset_mm / kEmulsionTexelMM;
        for (uint32_t k = 0; k < kEmulsionMaxCount; ++k) {
            dst.thresholds[k >> 2u][k & 3u] = s.count_thresholds[k];
        }
    }
}

void fillDyeDepositParams(const EmulsionSublayer& sub,
                          uint32_t record_index,
                          uint32_t sublayer_index,
                          uint32_t level_a,
                          uint32_t level_b,
                          uint32_t seed,
                          float mottle_amp,
                          float mottle_cycles,
                          EmulsionDepositParamsGPU& out) noexcept {
    out = EmulsionDepositParamsGPU{};
    out.tile_side        = kEmulsionTileSide;
    out.cells            = std::max(sub.cells, 1u);
    out.record_index     = record_index;
    out.sublayer_index   = sublayer_index;
    out.level_a          = level_a;
    out.level_b          = level_b;
    out.use_continuous   = sub.use_continuous_deposit ? 1u : 0u;
    out.seed             = seed;
    out.cell_size_texels = static_cast<float>(kEmulsionTileSide) / static_cast<float>(out.cells);
    out.edge             = sub.edge;
    const float texArea  = kEmulsionTexelMM * kEmulsionTexelMM;
    out.mean_per_texel   = sub.coated_per_mm2 * texArea;
    out.mottle_amp            = mottle_amp;
    out.mottle_cycles         = mottle_cycles;
    out.nucleation_spread_tex = sub.lobe_offset_mm / kEmulsionTexelMM;
    const float k0 = std::max(sub.smallest_sigma_mm, 0.0004f);
    const float kA = std::max(sub.level_decay_mm[level_a], 0.0004f);
    const float kB = std::max(sub.level_decay_mm[level_b], 0.0004f);
    out.mass_scale_a          = (k0 * k0) / (kA * kA);
    out.mass_scale_b          = (k0 * k0) / (kB * kB);
    for (uint32_t k = 0; k < kEmulsionMaxCount; ++k) {
        out.thresholds[k >> 2u][k & 3u] = sub.count_thresholds[k];
    }
    for (uint32_t l = 0; l < kEmulsionLevels; ++l) {
        out.fractions[l >> 2u][l & 3u] = sub.forming_fractions[l];
    }
}

void computeParsevalRowSigma48(const Float4* row,
                                float& out_sigma48_full_a,
                                float& out_sigma48_full_b) noexcept {
    const float meanA = row[0].x;
    const float meanB = row[0].z;
    double varTA = 0.0;
    double varTB = 0.0;
    for (uint32_t x = 0; x < kEmulsionTileSide; ++x) {
        varTA += static_cast<double>(row[x].y);
        varTB += static_cast<double>(row[x].w);
    }
    const double halfA = (meanA > 1e-5f && varTA > 0.0)
        ? (std::sqrt(varTA) / (static_cast<double>(kLn10f) * static_cast<double>(meanA)))
        : 0.0;
    const double halfB = (meanB > 1e-5f && varTB > 0.0)
        ? (std::sqrt(varTB) / (static_cast<double>(kLn10f) * static_cast<double>(meanB)))
        : 0.0;
    const double fullFactor = static_cast<double>(kSqrt2f) * static_cast<double>(kPeriodicAndHex48Factor);
    out_sigma48_full_a = static_cast<float>(halfA * fullFactor);
    out_sigma48_full_b = static_cast<float>(halfB * fullFactor);
}

} // namespace

EmulsionGrainEngine::EmulsionGrainEngine(compute::IGpuDevice& device,
                                         size_t max_fine_entries,
                                         uint64_t pitch_budget_bytes)
    : device_(device)
    , max_fine_entries_(std::max<size_t>(max_fine_entries, 1))
    , pitch_budget_bytes_(pitch_budget_bytes) {}

EmulsionGrainEngine::~EmulsionGrainEngine() {
    {
        std::lock_guard<std::mutex> lk(mtx_);
        for (auto& p : pitch_lru_) destroyPitchEntry(p);
        pitch_lru_.clear();
        for (auto& f : fine_lru_) destroyFineEntry(f);
        fine_lru_.clear();
        if (dummy_atlas_.atlas_tex.valid()) {
            device_.destroyTexture(dummy_atlas_.atlas_tex);
            dummy_atlas_.atlas_tex = {};
        }
        if (dummy_atlas_.table_buf.valid()) {
            device_.destroyBuffer(dummy_atlas_.table_buf);
            dummy_atlas_.table_buf = {};
        }
        dummy_atlas_ = {};
    }
    if (repeat_linear_sampler_.valid()) {
        device_.destroySampler(repeat_linear_sampler_);
        repeat_linear_sampler_ = {};
    }
}

void EmulsionGrainEngine::destroyFineEntry(FineEntry& e) {
    if (e.fine_atlas.valid()) {
        device_.destroyTexture(e.fine_atlas);
        e.fine_atlas = {};
    }
}

void EmulsionGrainEngine::destroyPitchEntry(PitchEntry& e) {
    if (e.atlas.atlas_tex.valid()) {
        device_.destroyTexture(e.atlas.atlas_tex);
        e.atlas.atlas_tex = {};
    }
    if (e.atlas.table_buf.valid()) {
        device_.destroyBuffer(e.atlas.table_buf);
        e.atlas.table_buf = {};
    }
}

uint32_t EmulsionGrainEngine::pitchGridSide(float eff_foot_x_um, float eff_foot_y_um) noexcept {
    // Pick optimal pitch grid M so every pixel is >= 3.3x oversampled (>1.65x Nyquist!) while fitting in GPU L2 cache!
    //   - minFoot < 3.2 um (>100 MP scans):   512 (0.75 um/texel, 32 MB)
    //   - minFoot < 8.5 um (24 MP / 4000dpi): 256 (1.50 um/texel,  8 MB -> fits Apple Silicon L2!)
    //   - minFoot >= 8.5 um (4K / 1080p):     128 (3.00 um/texel,  2 MB -> ultra-fast L2/SLC hit rate!)
    const float minFoot = std::min(eff_foot_x_um, eff_foot_y_um);
    if (minFoot < 3.2f) return 512u;
    return minFoot < 8.5f ? 256u : 128u;
}

uint64_t EmulsionGrainEngine::pitchAtlasBytes(uint32_t grid_side) noexcept {
    return static_cast<uint64_t>(grid_side) * grid_side * kEmulsionLevels * 8u; // RGBA16Float
}

uint64_t EmulsionGrainEngine::pitchBytesLocked() const noexcept {
    uint64_t bytes = 0;
    for (const auto& e : pitch_lru_) bytes += pitchAtlasBytes(e.atlas.grid_side);
    return bytes;
}

size_t EmulsionGrainEngine::pitchEntries() const noexcept {
    std::lock_guard<std::mutex> lk(mtx_);
    return pitch_lru_.size();
}

uint64_t EmulsionGrainEngine::pitchBytes() const noexcept {
    std::lock_guard<std::mutex> lk(mtx_);
    return pitchBytesLocked();
}

void EmulsionGrainEngine::evictUnpinnedPitchLocked(uint64_t incoming_bytes) {
    const size_t incoming = incoming_bytes > 0 ? 1u : 0u;
    while (pitch_lru_.size() + incoming > kMinPitchEntries
           && pitchBytesLocked() + incoming_bytes > pitch_budget_bytes_) {
        auto victim = pitch_lru_.end();
        for (auto it = pitch_lru_.end(); it != pitch_lru_.begin(); ) {
            --it;
            if (it->pin_count > 0) continue;
            if (it->thumbnail) {
                victim = it;
                break;
            }
            if (victim == pitch_lru_.end()) victim = it;
        }
        if (victim == pitch_lru_.end()) break;
        destroyPitchEntry(*victim);
        pitch_lru_.erase(victim);
    }
}

void EmulsionGrainEngine::pinPitch(compute::GpuTextureHandle atlas_tex) noexcept {
    if (!atlas_tex.valid()) return;
    std::lock_guard<std::mutex> lk(mtx_);
    for (auto& e : pitch_lru_) {
        if (e.atlas.atlas_tex == atlas_tex) {
            ++e.pin_count;
            return;
        }
    }
}

void EmulsionGrainEngine::unpinPitch(compute::GpuTextureHandle atlas_tex) noexcept {
    if (!atlas_tex.valid()) return;
    std::lock_guard<std::mutex> lk(mtx_);
    for (auto& e : pitch_lru_) {
        if (e.atlas.atlas_tex == atlas_tex) {
            if (e.pin_count > 0) --e.pin_count;
            break;
        }
    }
    evictUnpinnedPitchLocked(0);
}

bool EmulsionGrainEngine::isPitchAlive(compute::GpuTextureHandle atlas_tex) const noexcept {
    if (!atlas_tex.valid()) return false;
    std::lock_guard<std::mutex> lk(mtx_);
    if (dummy_atlas_.valid() && dummy_atlas_.atlas_tex == atlas_tex) return true;
    for (const auto& e : pitch_lru_) {
        if (e.atlas.atlas_tex == atlas_tex && e.atlas.valid()) return true;
    }
    return false;
}

void EmulsionGrainEngine::clearCache() {
    std::lock_guard<std::mutex> lk(mtx_);
    for (auto it = pitch_lru_.begin(); it != pitch_lru_.end(); ) {
        if (it->pin_count == 0) {
            destroyPitchEntry(*it);
            it = pitch_lru_.erase(it);
        } else {
            ++it;
        }
    }
    for (auto& f : fine_lru_) destroyFineEntry(f);
    fine_lru_.clear();
}

std::optional<PitchGrainAtlas> EmulsionGrainEngine::dummyPitchAtlas() {
    std::lock_guard<std::mutex> lk(mtx_);
    if (!repeat_linear_sampler_.valid()) {
        compute::SamplerDesc sd{};
        sd.linear_filter = true;
        sd.clamp_to_edge = false;
        repeat_linear_sampler_ = device_.createSampler(sd);
    }
    if (!repeat_linear_sampler_.valid()) return std::nullopt;
    if (!dummy_atlas_.valid()) {
        compute::TextureDesc td{
            1u, 1u, 1u,
            compute::PixelFormat::RGBA16Float,
            compute::TextureDim::Tex3D,
            compute::TextureUsage::Sampled,
            "EmulsionDummyAtlas3D"
        };
        dummy_atlas_.atlas_tex = device_.createTexture(td);
        constexpr size_t kTableBytes = 64u * 4u * sizeof(float);
        dummy_atlas_.table_buf = device_.createBuffer({
            kTableBytes,
            compute::BufferUsage::Storage | compute::BufferUsage::CopyDst,
            "EmulsionDummyTable"
        });
        if (!dummy_atlas_.atlas_tex.valid() || !dummy_atlas_.table_buf.valid()) {
            if (dummy_atlas_.atlas_tex.valid()) device_.destroyTexture(dummy_atlas_.atlas_tex);
            if (dummy_atlas_.table_buf.valid()) device_.destroyBuffer(dummy_atlas_.table_buf);
            dummy_atlas_ = {};
            return std::nullopt;
        }
        std::array<uint8_t, kTableBytes> zeros{};
        device_.uploadBuffer(dummy_atlas_.table_buf, zeros);
        dummy_atlas_.sampler = repeat_linear_sampler_;
        dummy_atlas_.grid_side = 1u;
    }
    return dummy_atlas_;
}

bool EmulsionGrainEngine::ensurePipelines(bool fail_on_archive_miss) {
    if (pipelines_ready_) return true;
    pso_deposit_dye_  = device_.createComputePipeline("emulsion_deposit_dye",      "emulsionDepositDye",       fail_on_archive_miss);
    pso_fft_512_      = device_.createComputePipeline("emulsion_fft_512",          "emulsionFft512",           fail_on_archive_miss);
    pso_synth_silver_ = device_.createComputePipeline("emulsion_synthesize_silver","emulsionSynthesizeSilver", fail_on_archive_miss);
    pso_pack_fine_    = device_.createComputePipeline("emulsion_pack_fine_atlas",  "emulsionPackFineAtlas",    fail_on_archive_miss);
    pso_aperture_     = device_.createComputePipeline("emulsion_aperture_convolve","emulsionApertureConvolve", fail_on_archive_miss);
    pso_pitch_stats_  = device_.createComputePipeline("emulsion_pitch_stats",      "emulsionPitchStats",       fail_on_archive_miss);
    pso_pitch_norm_   = device_.createComputePipeline("emulsion_pitch_normalize",  "emulsionPitchNormalize",   fail_on_archive_miss);
    if (!repeat_linear_sampler_.valid()) {
        compute::SamplerDesc sd{};
        sd.linear_filter = true;
        sd.clamp_to_edge = false; // Periodic repeat on XY; Z is strictly clamped inside [0.5/16, 15.5/16].
        repeat_linear_sampler_ = device_.createSampler(sd);
    }
    pipelines_ready_ = pso_deposit_dye_.valid() && pso_fft_512_.valid() && pso_synth_silver_.valid() &&
                       pso_pack_fine_.valid() && pso_aperture_.valid() && pso_pitch_stats_.valid() &&
                       pso_pitch_norm_.valid() && repeat_linear_sampler_.valid();
    return pipelines_ready_;
}

bool EmulsionGrainEngine::prewarmPipelines(bool fail_on_archive_miss) {
    std::lock_guard<std::mutex> lk(mtx_);
    return ensurePipelines(fail_on_archive_miss);
}

uint64_t EmulsionGrainEngine::hashFineKey(const EmulsionGrainRequest& req) const noexcept {
    uint64_t h = 14695981039346656037ull;
    const auto& s = *req.stock;
    h = hashString(h, s.id);
    h = fnvMix64(h, s.material ? s.material->content_hash : 0ull);
    h = hashFloatBits(h, s.grain_rms_48um);
    h = hashFloatBits(h, s.grain_clump_radius_mm);
    h = fnvMix64(h, static_cast<uint64_t>(s.grain_density_law));
    h = hashFloatBits(h, s.grain_fog_density);
    h = hashFloatBits(h, s.crystal_radius_span);
    h = hashFloatBits(h, s.crystal_coating_scale);
    for (float sh : s.crystal_sublayer_shares) h = hashFloatBits(h, sh);
    for (float lw : s.grain_layer_weights) h = hashFloatBits(h, lw);
    for (float f : req.extra_fog_d) h = hashFloatBits(h, std::round(f * 1000.0f));
    h = hashFloatBits(h, std::round(std::clamp(req.mottle_share, 0.0f, 0.9f) * 200.0f));
    h = hashFloatBits(h, std::round(std::clamp(req.mottle_ratio, 1.0f, 8.0f) * 20.0f));
    h = fnvMix64(h, req.include_bleach_silver ? 1ull : 0ull);
    h = fnvMix64(h, req.emulsion_seed);
    h = fnvMix64(h, req.reference_stock ? 1ull : 0ull);
    // Include H&D curve endpoints so modified/custom stocks never alias.
    for (int c = 0; c < 3; ++c) {
        if (!s.hd_curves[c].density.empty()) {
            h = hashFloatBits(h, s.hd_curves[c].density.front());
            h = hashFloatBits(h, s.hd_curves[c].density.back());
            h = hashFloatBits(h, s.hd_curves[c].evaluate(0.0f));
        }
    }
    return h;
}

uint64_t EmulsionGrainEngine::hashPitchKey(uint64_t fine_key,
                                           float eff_foot_x_um,
                                           float eff_foot_y_um,
                                           float grain_softness,
                                           const assets::ResolvedFilmStock& stock) const noexcept {
    uint64_t h = fine_key;
    // Quantize pixel footprint to ~0.5% steps so smooth zoom/resize hits cache without visible pops.
    const auto qFoot = [](float um) noexcept -> int32_t {
        return static_cast<int32_t>(std::lround(std::log(std::max(um, 0.5f)) * 200.0f));
    };
    h = fnvMix64(h, static_cast<uint64_t>(qFoot(eff_foot_x_um)));
    h = fnvMix64(h, static_cast<uint64_t>(qFoot(eff_foot_y_um)));
    h = fnvMix64(h, static_cast<uint64_t>(std::lround(std::clamp(grain_softness, 0.0f, 3.0f) * 100.0f)));
    // Include full target sigma curve parameters in case density profile or reversal profile differs.
    h = hashFloatBits(h, stock.grain_reversal_exponent);
    h = hashFloatBits(h, stock.grain_reversal_shoulder);
    for (int c = 0; c < 3; ++c) {
        for (int j = 0; j < 6; ++j) {
            h = hashFloatBits(h, stock.grain_density_profile[c][j]);
        }
    }
    return h;
}

bool EmulsionGrainEngine::buildFineEmulsion(const EmulsionGrainRequest& req, FineEntry& out_entry) {
    // 1. Solve first-principles crystal emulsion population on CPU (< 0.5 ms).
    // Always synthesize at canonical 1.0x spatial scale; `grain_size_scale` is applied smoothly via
    // effective footprint pitch + film-mm coordinate scaling so slider drags never rebuild the fine atlas!
    CrystalEmulsion em = CrystalEmulsion::build(*req.stock,
                                                req.reference_stock,
                                                req.extra_fog_d,
                                                1.0f,
                                                req.include_bleach_silver);

    const bool isMono = em.is_monochrome;
    const bool hasSilverW = !isMono && em.has_bleach_silver;
    // Monochrome synthesizes 4 completely independent random realizations of the silver emulsion into
    // RGBA (4x unique non-repeating area, 16x stratum combinations, zero extra VRAM or runtime fetches!).
    const uint32_t numSynthSlots = isMono ? 4u : (hasSilverW ? 4u : 3u);
    const uint32_t numRecords = isMono ? 1u : numSynthSlots;

    // Physical 2-octave log-normal Cox modulation (coating thickness & developer-activity micro-fluctuation
    // over ~16-40 um): calibrated directly to the stock's 48 um granularity so mesoscale organic clumping
    // accounts for `mottleShare` of 48 um variance without ever swamping individual dye clouds / silver filaments.
    const float mottleShare = std::clamp(req.mottle_share, 0.0f, 0.9f);
    const float mottleAmp = (mottleShare > 1e-4f)
        ? std::clamp(6.5f * req.stock->grain_rms_48um * std::sqrt(mottleShare / std::max(1.0f - mottleShare, 0.15f)), 0.0f, 0.30f)
        : 0.0f;
    const float clumpMM = std::max(req.stock->grain_clump_radius_mm, 0.0020f);
    const float mottleLenMM = std::clamp(clumpMM * std::clamp(req.mottle_ratio, 2.0f, 8.0f), 0.028f, 0.056f);
    const float mottleCycles = std::clamp(std::round(kEmulsionPeriodMM / mottleLenMM), 6.0f, 12.0f);

    // 2. Allocate temporary synthesis scratch textures (immediately freed at end of buildFineEmulsion!).
    const compute::TextureDesc tex512Desc{
        kEmulsionTileSide, kEmulsionTileSide, 1,
        compute::PixelFormat::RGBA32Float,
        compute::TextureDim::Tex2D,
        compute::TextureUsage::Sampled | compute::TextureUsage::Storage,
        "EmulsionSynthScratch"
    };
    const compute::TextureDesc parsevalDesc{
        kEmulsionTileSide, 32u, 1,
        compute::PixelFormat::RGBA32Float,
        compute::TextureDim::Tex2D,
        compute::TextureUsage::Storage | compute::TextureUsage::CopySrc,
        "EmulsionParsevalRows"
    };
    const compute::TextureDesc fineAtlasDesc{
        kEmulsionTileSide, kEmulsionTileSide, kEmulsionLevels,
        compute::PixelFormat::RGBA16Float,
        compute::TextureDim::Tex3D,
        compute::TextureUsage::Sampled | compute::TextureUsage::Storage,
        "EmulsionFineAtlas3D"
    };

    compute::GpuTextureHandle tex_deposit  = device_.createTexture(tex512Desc);
    compute::GpuTextureHandle tex_fft_tmp  = device_.createTexture(tex512Desc);
    compute::GpuTextureHandle tex_accum_a  = device_.createTexture(tex512Desc);
    compute::GpuTextureHandle tex_accum_b  = device_.createTexture(tex512Desc);
    compute::GpuTextureHandle tex_parseval = device_.createTexture(parsevalDesc);
    std::array<compute::GpuTextureHandle, 4> tex_rec{};
    for (uint32_t r = 0; r < numSynthSlots; ++r) {
        tex_rec[r] = device_.createTexture(tex512Desc);
    }
    compute::GpuTextureHandle fine_atlas = device_.createTexture(fineAtlasDesc);

    auto cleanupScratch = [&]() {
        if (tex_deposit.valid())  device_.destroyTexture(tex_deposit);
        if (tex_fft_tmp.valid())  device_.destroyTexture(tex_fft_tmp);
        if (tex_accum_a.valid())  device_.destroyTexture(tex_accum_a);
        if (tex_accum_b.valid())  device_.destroyTexture(tex_accum_b);
        if (tex_parseval.valid()) device_.destroyTexture(tex_parseval);
        for (auto& t : tex_rec) {
            if (t.valid()) device_.destroyTexture(t);
        }
    };

    bool allocOk = tex_deposit.valid() && tex_fft_tmp.valid() && tex_accum_a.valid() &&
                   tex_accum_b.valid() && tex_parseval.valid() && fine_atlas.valid();
    for (uint32_t r = 0; r < numSynthSlots; ++r) allocOk = allocOk && tex_rec[r].valid();
    if (!allocOk) {
        cleanupScratch();
        if (fine_atlas.valid()) device_.destroyTexture(fine_atlas);
        return false;
    }

    // Helper: encode synthesis of ONE record/slot `slot` for a level pair (levelA, levelB) -> writes final
    // half-coat density (dye) or transmittance (silver) into `dstTex` AND appends Parseval 48 um row `parsevalRow`.
    static constexpr std::array<uint32_t, 4> kMonoBankSeedMix = {0u, 0x9E3779B9u, 0x85EBCA6Bu, 0xC2B2AE35u};
    auto encodeRecordPair = [&](compute::IGpuCommandEncoder& enc,
                                uint32_t slot,
                                uint32_t levelA,
                                uint32_t levelB,
                                compute::GpuTextureHandle dstTex,
                                uint32_t parsevalRow) {
        const uint32_t recIdx = isMono ? 0u : slot;
        const uint32_t slotSeed = isMono ? (req.emulsion_seed ^ kMonoBankSeedMix[slot & 3u]) : req.emulsion_seed;
        const auto& rec = em.records[recIdx];
        if (rec.is_silver) {
            EmulsionSilverParamsGPU sp{};
            fillSilverParams(rec, slot, levelA, levelB, slotSeed, mottleAmp, mottleCycles, sp);
            const compute::BufferBinding bufs[1] = {compute::BufferBinding::inlineBytes(&sp, sizeof(sp))};
            const compute::TextureBinding texs[1] = {{dstTex}};
            enc.dispatchCompute(pso_synth_silver_, {bufs, texs, {}}, kEmulsionTileSide, kEmulsionTileSide, 1, 16, 16, 1);

            // Parseval 48 um on linear transmittance (mode 0, accumulate=0 -> mode 3, row=parsevalRow).
            EmulsionFftParamsGPU fp0{};
            fp0.mode = 0u;
            fp0.accumulate = 0u;
            const compute::BufferBinding fb0[1] = {compute::BufferBinding::inlineBytes(&fp0, sizeof(fp0))};
            const compute::TextureBinding ft0[3] = {{dstTex}, {dstTex}, {tex_fft_tmp}};
            enc.dispatchCompute(pso_fft_512_, {fb0, ft0, {}}, kEmulsionTileSide * 256u, 1, 1, 256, 1, 1);

            EmulsionFftParamsGPU fp3{};
            fp3.mode = 3u;
            fp3.accumulate = parsevalRow;
            fp3.texel_mm = kEmulsionTexelMM;
            fp3.aperture_d_mm = 2.0f * kAperture48RadiusMM;
            fp3.hex_spacing_mm = kEmulsionHexSpacingMM;
            const compute::BufferBinding fb3[1] = {compute::BufferBinding::inlineBytes(&fp3, sizeof(fp3))};
            const compute::TextureBinding ft3[3] = {{tex_fft_tmp}, {tex_fft_tmp}, {tex_parseval}};
            enc.dispatchCompute(pso_fft_512_, {fb3, ft3, {}}, kEmulsionTileSide * 256u, 1, 1, 256, 1, 1);
            return;
        }

        // Chromogenic dye record: synthesize each active sublayer via discrete crystal deposit + 2D FFT Jarvis
        // diffusion + local coupler saturation, accumulating cleanly into `dstTex`!
        bool hasAccum = false;
        compute::GpuTextureHandle curAccum = tex_accum_a;
        compute::GpuTextureHandle nxtAccum = tex_accum_b;
        uint32_t activeCount = 0u;
        for (uint32_t b = 0; b < kEmulsionSublayers; ++b) {
            if (rec.sublayers[b].active) ++activeCount;
        }
        uint32_t seenActive = 0u;
        for (uint32_t b = 0; b < kEmulsionSublayers; ++b) {
            const auto& sub = rec.sublayers[b];
            if (!sub.active) continue;
            ++seenActive;
            const bool isLast = (seenActive == activeCount);
            const compute::GpuTextureHandle outTarget = isLast ? dstTex : nxtAccum;

            // Step A: Crystal-by-crystal Poisson deposit (or compound-Poisson-Gamma for ultra-dense slow sublayers).
            EmulsionDepositParamsGPU dp{};
            fillDyeDepositParams(sub, slot, b, levelA, levelB, slotSeed, mottleAmp, mottleCycles, dp);
            {
                const compute::BufferBinding bufs[1] = {compute::BufferBinding::inlineBytes(&dp, sizeof(dp))};
                const compute::TextureBinding texs[1] = {{tex_deposit}};
                enc.dispatchCompute(pso_deposit_dye_, {bufs, texs, {}}, kEmulsionTileSide, kEmulsionTileSide, 1, 16, 16, 1);
            }

            // Step B: H-FWD FFT (tex_deposit -> tex_fft_tmp).
            {
                EmulsionFftParamsGPU fp{};
                fp.mode = 0u;
                fp.accumulate = 0u;
                const compute::BufferBinding bufs[1] = {compute::BufferBinding::inlineBytes(&fp, sizeof(fp))};
                const compute::TextureBinding texs[3] = {{tex_deposit}, {tex_deposit}, {tex_fft_tmp}};
                enc.dispatchCompute(pso_fft_512_, {bufs, texs, {}}, kEmulsionTileSide * 256u, 1, 1, 256, 1, 1);
            }

            // Step C: Fused V-FWD + exact level-dependent Jarvis [1 + (2*pi*k_eff(level)*f)^2]^(-3/2) + V-INV in SRAM.
            {
                EmulsionFftParamsGPU fp{};
                fp.mode = 1u;
                fp.decay_mm   = std::max(sub.level_decay_mm[levelA], 0.0004f);
                fp.decay_mm_b = std::max(sub.level_decay_mm[levelB], 0.0004f);
                fp.texel_mm   = kEmulsionTexelMM;
                const compute::BufferBinding bufs[1] = {compute::BufferBinding::inlineBytes(&fp, sizeof(fp))};
                const compute::TextureBinding texs[3] = {{tex_fft_tmp}, {tex_fft_tmp}, {tex_deposit}};
                enc.dispatchCompute(pso_fft_512_, {bufs, texs, {}}, kEmulsionTileSide * 256u, 1, 1, 256, 1, 1);
            }

            // Step D: H-INV + coupler saturation C*(1 - exp(-demand)) + accumulate (tex_deposit -> outTarget).
            {
                EmulsionFftParamsGPU fp{};
                fp.mode = 2u;
                fp.accumulate = hasAccum ? 1u : 0u;
                fp.capacity = std::max(sub.capacity, 0.02f);
                const compute::BufferBinding bufs[1] = {compute::BufferBinding::inlineBytes(&fp, sizeof(fp))};
                const compute::TextureBinding texs[3] = {{tex_deposit}, {hasAccum ? curAccum : tex_deposit}, {outTarget}};
                enc.dispatchCompute(pso_fft_512_, {bufs, texs, {}}, kEmulsionTileSide * 256u, 1, 1, 256, 1, 1);
            }

            hasAccum = true;
            if (!isLast) std::swap(curAccum, nxtAccum);
        }

        // Parseval 48 um readout on linear transmittance exp(-ln10 * D_half) directly from `dstTex`!
        {
            EmulsionFftParamsGPU fp0{};
            fp0.mode = 0u;
            fp0.accumulate = 1u; // On-the-fly D -> exp(-ln10 * D) conversion!
            const compute::BufferBinding bufs[1] = {compute::BufferBinding::inlineBytes(&fp0, sizeof(fp0))};
            const compute::TextureBinding texs[3] = {{dstTex}, {dstTex}, {tex_fft_tmp}};
            enc.dispatchCompute(pso_fft_512_, {bufs, texs, {}}, kEmulsionTileSide * 256u, 1, 1, 256, 1, 1);
        }
        {
            EmulsionFftParamsGPU fp3{};
            fp3.mode = 3u;
            fp3.accumulate = parsevalRow;
            fp3.texel_mm = kEmulsionTexelMM;
            fp3.aperture_d_mm = 2.0f * kAperture48RadiusMM;
            fp3.hex_spacing_mm = kEmulsionHexSpacingMM;
            const compute::BufferBinding bufs[1] = {compute::BufferBinding::inlineBytes(&fp3, sizeof(fp3))};
            const compute::TextureBinding texs[3] = {{tex_fft_tmp}, {tex_fft_tmp}, {tex_parseval}};
            enc.dispatchCompute(pso_fft_512_, {bufs, texs, {}}, kEmulsionTileSide * 256u, 1, 1, 256, 1, 1);
        }
    };

    double totalGpuMs = 0.0;
    // One record at a time: the display shares this GPU, and the whole atlas at once would hold up its frames.
    const auto submitShort = [&](const auto& record) {
        compute::DispatchStats st{};
        const bool ok = device_.submitAndWait(record, &st);
        totalGpuMs += st.gpu_ms;
        return ok;
    };

    // 3. Fast 1-pass GPU anchor refinement (~1 ms): probe ONLY non-silver dye records' anchor levels
    //    so physical crystal count & coupler nonlinearity sit right on the stock's true RMS regime!
    if (!isMono) {
        std::array<uint32_t, 4> anchorIdx{};
        for (uint32_t r = 0; r < numRecords; ++r) {
            const float t = CrystalEmulsion::densityToLevelT(em.records[r].anchor_net_d, em.records[r].d_max);
            anchorIdx[r] = std::clamp(static_cast<uint32_t>(std::lround(t)), 1u, kEmulsionLevels - 1u);
        }
        bool okProbe = true;
        for (uint32_t r = 0; okProbe && r < numRecords; ++r) {
            if (em.records[r].is_silver) continue;
            okProbe = submitShort([&](compute::IGpuCommandEncoder& enc) {
                encodeRecordPair(enc, r, anchorIdx[r], anchorIdx[r], tex_rec[r], r);
            });
        }
        if (okProbe) {
            std::vector<Float4> pRows(static_cast<size_t>(kEmulsionTileSide) * 32u);
            if (device_.readbackTexture2D(tex_parseval,
                                          std::span<uint8_t>(reinterpret_cast<uint8_t*>(pRows.data()),
                                                             pRows.size() * sizeof(Float4)))) {
                for (uint32_t r = 0; r < numRecords; ++r) {
                    if (em.records[r].is_silver) continue;
                    float simA = 0.0f, simB = 0.0f;
                    computeParsevalRowSigma48(&pRows[static_cast<size_t>(r) * kEmulsionTileSide], simA, simB);
                    const float target = em.records[r].target_sigma48[anchorIdx[r]];
                    if (simA > 1e-5f && target > 1e-5f) {
                        const float ratio = target / simA;
                        if (std::abs(ratio - 1.0f) > 0.12f) {
                            // Variance scales roughly linearly with dye_per_cloud (sqrt in RMS).
                            const float factor = std::clamp(ratio * ratio, 0.25f, 4.0f);
                            em.rescaleRecord(static_cast<int>(r), factor);
                        }
                    }
                }
            }
        }
    }

    // 4. Full 16-level GPU synthesis + packing into 512x512x16 RGBA16Float Fine Atlas + exact Parseval 48 um
    //    measurement across ALL 8 level pairs x numSynthSlots.
    bool okMain = true;
    for (uint32_t pair = 0; okMain && pair < kEmulsionLevels / 2u; ++pair) {
        const uint32_t lvlA = pair * 2u;
        const uint32_t lvlB = pair * 2u + 1u;
        for (uint32_t r = 0; okMain && r < numSynthSlots; ++r) {
            const uint32_t parsevalRow = r * 8u + pair; // Rows 0..31!
            okMain = submitShort([&](compute::IGpuCommandEncoder& enc) {
                encodeRecordPair(enc, r, lvlA, lvlB, tex_rec[r], parsevalRow);
            });
        }
        okMain = okMain && submitShort([&](compute::IGpuCommandEncoder& enc) {
            // Pack all active records (or 4 independent mono silver banks) into fine_atlas slices (lvlA, lvlB).
            EmulsionPackParamsGPU pp{};
            pp.tile_side     = kEmulsionTileSide;
            pp.level_a       = lvlA;
            pp.level_b       = lvlB;
            pp.is_mono       = isMono ? 1u : 0u;
            pp.has_silver_w  = hasSilverW ? 1u : 0u;
            pp.src0_is_trans = em.records[0].is_silver ? 1u : 0u;

            const compute::BufferBinding bufs[1] = {compute::BufferBinding::inlineBytes(&pp, sizeof(pp))};
            const compute::TextureBinding texs[5] = {
                {tex_rec[0]},
                {tex_rec[1]},
                {tex_rec[2]},
                {(isMono || hasSilverW) ? tex_rec[3] : tex_rec[0]},
                {fine_atlas}
            };
            enc.dispatchCompute(pso_pack_fine_, {bufs, texs, {}}, kEmulsionTileSide, kEmulsionTileSide, 1, 16, 16, 1);
        });
    }

    if (!okMain) {
        cleanupScratch();
        device_.destroyTexture(fine_atlas);
        return false;
    }

    // 5. Read back tiny 512 x 32 Parseval table (256 KB) and extract exact simulated 48 um RMS per record & level.
    std::vector<Float4> parsevalRows(static_cast<size_t>(kEmulsionTileSide) * 32u);
    const bool okRead = device_.readbackTexture2D(
        tex_parseval,
        std::span<uint8_t>(reinterpret_cast<uint8_t*>(parsevalRows.data()),
                           parsevalRows.size() * sizeof(Float4)));
    cleanupScratch();

    if (!okRead) {
        device_.destroyTexture(fine_atlas);
        return false;
    }

    out_entry.fine_atlas   = fine_atlas;
    out_entry.emulsion     = std::move(em);
    out_entry.build_gpu_ms = totalGpuMs;
    for (auto& arr : out_entry.sim_sigma48) arr.fill(0.0f);

    for (uint32_t r = 0; r < numSynthSlots; ++r) {
        for (uint32_t pair = 0; pair < kEmulsionLevels / 2u; ++pair) {
            const uint32_t rowIdx = r * 8u + pair;
            float sigA = 0.0f, sigB = 0.0f;
            computeParsevalRowSigma48(&parsevalRows[static_cast<size_t>(rowIdx) * kEmulsionTileSide], sigA, sigB);
            out_entry.sim_sigma48[r][pair * 2u]      = sigA;
            out_entry.sim_sigma48[r][pair * 2u + 1u] = sigB;
        }
    }
    ++fine_builds_;
    return true;
}

EmulsionGrainEngine::FineEntry* EmulsionGrainEngine::getOrBuildFine(const EmulsionGrainRequest& req, bool& out_hit) {
    const uint64_t fKey = hashFineKey(req);
    for (auto it = fine_lru_.begin(); it != fine_lru_.end(); ++it) {
        if (it->key == fKey) {
            fine_lru_.splice(fine_lru_.begin(), fine_lru_, it);
            out_hit = true;
            return &fine_lru_.front();
        }
    }
    out_hit = false;

    // Evict oldest fine entries BEFORE allocating scratch textures so peak VRAM stays strictly bounded!
    while (fine_lru_.size() >= max_fine_entries_) {
        destroyFineEntry(fine_lru_.back());
        fine_lru_.pop_back();
    }

    FineEntry built{};
    built.key = fKey;
    if (!buildFineEmulsion(req, built)) {
        return nullptr;
    }
    fine_lru_.push_front(std::move(built));
    return &fine_lru_.front();
}

bool EmulsionGrainEngine::buildPitchAtlas(const FineEntry& fine,
                                          float eff_foot_x_um,
                                          float eff_foot_y_um,
                                          float grain_softness,
                                          float coarse_scale,
                                          PitchGrainAtlas& out_atlas) {
    const uint32_t gridSide = pitchGridSide(eff_foot_x_um, eff_foot_y_um);
    const uint32_t stride = kEmulsionTileSide / gridSide; // 1, 2, or 4

    // Build exact per-channel separable Box(W) * Gaussian(sigma_opt, c) kernels for X and Y.
    int32_t radX = 1, radY = 1;
    std::vector<Float4> kernX, kernY;
    const bool isReversal = fine.emulsion.records[0].is_reversal;
    buildSeparableApertureKernel(eff_foot_x_um, stride, grain_softness, fine.emulsion.is_monochrome, isReversal, radX, kernX);
    buildSeparableApertureKernel(eff_foot_y_um, stride, grain_softness, fine.emulsion.is_monochrome, isReversal, radY, kernY);

    // Upload 1D kernels + allocate stats buffer (112 x Float4 = 1.75 KB: mean, var, m3, cov_px, var48, cov48, cross48 per level).
    compute::GpuBufferHandle buf_kx = device_.createBuffer({
        kernX.size() * sizeof(Float4), compute::BufferUsage::Storage, "EmulsionKernX"
    });
    compute::GpuBufferHandle buf_ky = device_.createBuffer({
        kernY.size() * sizeof(Float4), compute::BufferUsage::Storage, "EmulsionKernY"
    });
    compute::GpuBufferHandle buf_stats = device_.createBuffer({
        static_cast<uint64_t>(kEmulsionLevels) * 7u * sizeof(Float4),
        compute::BufferUsage::Storage | compute::BufferUsage::CopySrc,
        "EmulsionPitchStats"
    });
    compute::GpuTextureHandle tex_h = device_.createTexture({
        gridSide, kEmulsionTileSide, kEmulsionLevels,
        compute::PixelFormat::RGBA16Float,
        compute::TextureDim::Tex3D,
        compute::TextureUsage::Sampled | compute::TextureUsage::Storage,
        "EmulsionPitchH"
    });
    compute::GpuTextureHandle tex_raw_d = device_.createTexture({
        gridSide, gridSide, kEmulsionLevels,
        compute::PixelFormat::RGBA16Float,
        compute::TextureDim::Tex3D,
        compute::TextureUsage::Sampled | compute::TextureUsage::Storage,
        "EmulsionPitchRawD"
    });

    auto cleanupPass1 = [&]() {
        if (buf_kx.valid())    device_.destroyBuffer(buf_kx);
        if (buf_ky.valid())    device_.destroyBuffer(buf_ky);
        if (tex_h.valid())     device_.destroyTexture(tex_h);
    };

    if (!buf_kx.valid() || !buf_ky.valid() || !buf_stats.valid() || !tex_h.valid() || !tex_raw_d.valid()) {
        cleanupPass1();
        if (buf_stats.valid()) device_.destroyBuffer(buf_stats);
        if (tex_raw_d.valid()) device_.destroyTexture(tex_raw_d);
        return false;
    }

    const bool okUpX = device_.uploadBuffer(buf_kx, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(kernX.data()), kernX.size() * sizeof(Float4)));
    const bool okUpY = device_.uploadBuffer(buf_ky, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(kernY.data()), kernY.size() * sizeof(Float4)));
    if (!okUpX || !okUpY) {
        cleanupPass1();
        device_.destroyBuffer(buf_stats);
        device_.destroyTexture(tex_raw_d);
        return false;
    }

    // Pass 1: H convolve -> V convolve (-log10(T)) -> exact GPU pitch statistics reduction!
    compute::DispatchStats st1{};
    const bool ok1 = device_.submitAndWait([&](compute::IGpuCommandEncoder& enc) {
        {
            EmulsionApertureParamsGPU ap{};
            ap.in_w   = kEmulsionTileSide;
            ap.in_h   = kEmulsionTileSide;
            ap.out_w  = gridSide;
            ap.out_h  = kEmulsionTileSide;
            ap.levels = kEmulsionLevels;
            ap.dir    = 0u;
            ap.stride = stride;
            ap.radius = radX;
            const compute::BufferBinding bufs[2] = {
                compute::BufferBinding::inlineBytes(&ap, sizeof(ap)),
                {buf_kx, 0}
            };
            const compute::TextureBinding texs[2] = {{fine.fine_atlas}, {tex_h}};
            enc.dispatchCompute(pso_aperture_, {bufs, texs, {}}, gridSide, kEmulsionTileSide, kEmulsionLevels, 16, 16, 1);
        }
        {
            EmulsionApertureParamsGPU ap{};
            ap.in_w   = gridSide;
            ap.in_h   = kEmulsionTileSide;
            ap.out_w  = gridSide;
            ap.out_h  = gridSide;
            ap.levels = kEmulsionLevels;
            ap.dir    = 1u;
            ap.stride = stride;
            ap.radius = radY;
            const compute::BufferBinding bufs[2] = {
                compute::BufferBinding::inlineBytes(&ap, sizeof(ap)),
                {buf_ky, 0}
            };
            const compute::TextureBinding texs[2] = {{tex_h}, {tex_raw_d}};
            enc.dispatchCompute(pso_aperture_, {bufs, texs, {}}, gridSide, gridSide, kEmulsionLevels, 16, 16, 1);
        }
        {
            EmulsionPitchStatsParamsGPU sp{};
            sp.side   = gridSide;
            sp.levels = kEmulsionLevels;
            const compute::BufferBinding bufs[2] = {
                compute::BufferBinding::inlineBytes(&sp, sizeof(sp)),
                {buf_stats, 0}
            };
            const compute::TextureBinding texs[1] = {{tex_raw_d}};
            enc.dispatchCompute(pso_pitch_stats_, {bufs, texs, {}}, kEmulsionLevels * 256u, 1, 1, 256, 1, 1);
        }
    }, &st1);

    // Free tex_h & kernels BEFORE creating final pitch_atlas so peak VRAM never stacks 3x M^2*16 textures!
    cleanupPass1();

    if (!ok1) {
        device_.destroyBuffer(buf_stats);
        device_.destroyTexture(tex_raw_d);
        return false;
    }

    // Read back tiny 1.75 KB pitch stats buffer (112 Float4s).
    std::array<Float4, kEmulsionLevels * 7u> stats{};
    const bool okRead = device_.readbackBuffer(
        buf_stats,
        std::span<uint8_t>(reinterpret_cast<uint8_t*>(stats.data()), stats.size() * sizeof(Float4)));
    if (!okRead) {
        device_.destroyBuffer(buf_stats);
        device_.destroyTexture(tex_raw_d);
        return false;
    }

    // Allocate final unit-variance Texture3D & 1.25 KB gGrainTable buffer (64 per-record + 16 cross-channel 48um corr).
    compute::GpuTextureHandle pitch_atlas = device_.createTexture({
        gridSide, gridSide, kEmulsionLevels,
        compute::PixelFormat::RGBA16Float,
        compute::TextureDim::Tex3D,
        compute::TextureUsage::Sampled | compute::TextureUsage::Storage,
        "EmulsionPitchUnitAtlas3D"
    });
    compute::GpuBufferHandle table_buf = device_.createBuffer({
        static_cast<uint64_t>(5u * kEmulsionLevels) * sizeof(Float4),
        compute::BufferUsage::Storage,
        "EmulsionGrainTable"
    });
    if (!pitch_atlas.valid() || !table_buf.valid()) {
        if (pitch_atlas.valid()) device_.destroyTexture(pitch_atlas);
        if (table_buf.valid())   device_.destroyBuffer(table_buf);
        device_.destroyBuffer(buf_stats);
        device_.destroyTexture(tex_raw_d);
        return false;
    }

    // Pass 2: Normalize raw pitch densities into zero-mean unit-variance RGBA16Float Texture3D.
    compute::DispatchStats st2{};
    const bool ok2 = device_.submitAndWait([&](compute::IGpuCommandEncoder& enc) {
        EmulsionNormParamsGPU np{};
        np.side   = gridSide;
        np.levels = kEmulsionLevels;
        const compute::BufferBinding bufs[2] = {
            compute::BufferBinding::inlineBytes(&np, sizeof(np)),
            {buf_stats, 0}
        };
        const compute::TextureBinding texs[2] = {{tex_raw_d}, {pitch_atlas}};
        enc.dispatchCompute(pso_pitch_norm_, {bufs, texs, {}}, gridSide, gridSide, kEmulsionLevels, 16, 16, 1);
    }, &st2);

    device_.destroyBuffer(buf_stats);
    device_.destroyTexture(tex_raw_d);

    if (!ok2) {
        device_.destroyTexture(pitch_atlas);
        device_.destroyBuffer(table_buf);
        return false;
    }

    // Build 64-entry runtime calibration table `gGrainTable`:
    //   table[r * 16 + k] = (sigma_full, rho48_next, skew_half, r48_ratio)
    //   where r48_ratio = sim48 / sqrt(2 * varK) is the exact 48 um-to-pixel RMS ratio of normalized slice k
    //   (so target_sigma48[k] == sigma_full * r48_ratio).
    auto getComp = [](const Float4& v, uint32_t c) noexcept -> float {
        switch (c) {
            case 0u: return v.x;
            case 1u: return v.y;
            case 2u: return v.z;
            default: return v.w;
        }
    };

    const bool isMono = fine.emulsion.is_monochrome;
    const bool hasSilverW = !isMono && fine.emulsion.has_bleach_silver;
    const uint32_t numRecords = isMono ? 1u : (hasSilverW ? 4u : 3u);

    std::array<Float4, 5u * kEmulsionLevels> grainTable{};
    out_atlas = PitchGrainAtlas{};
    out_atlas.atlas_tex              = pitch_atlas;
    out_atlas.table_buf              = table_buf;
    out_atlas.sampler                = repeat_linear_sampler_;
    out_atlas.is_monochrome          = isMono;
    out_atlas.has_bleach_silver      = hasSilverW;
    out_atlas.isotropic_rot          = (std::abs(eff_foot_x_um - eff_foot_y_um) <= 0.02f * std::max(eff_foot_x_um, eff_foot_y_um));
    out_atlas.coarse_footprint_scale = coarse_scale;
    out_atlas.grid_side              = gridSide;
    out_atlas.build_gpu_ms           = st1.gpu_ms + st2.gpu_ms;

    for (uint32_t r = 0; r < 4u; ++r) {
        out_atlas.d_max[r] = (r < numRecords) ? fine.emulsion.records[r].d_max : 2.0f;
        out_atlas.sigma_full[r].fill(0.0f);
    }

    std::array<std::array<uint32_t, kEmulsionLevels>, 4u> usedSlices{};
    for (uint32_t r = 0; r < numRecords; ++r) {
        // Resolve which source slice `EmulsionPitchNormalize` used for every level `k`.
        auto& usedSlice = usedSlices[r];
        for (uint32_t k = 0; k < kEmulsionLevels; ++k) {
            uint32_t u = k;
            if (getComp(stats[k * 7u + 1u], r) <= 1e-12f) {
                for (uint32_t step = 1u; step < kEmulsionLevels; ++step) {
                    if (k + step < kEmulsionLevels && getComp(stats[(k + step) * 7u + 1u], r) > 1e-12f) {
                        u = k + step;
                        break;
                    }
                    if (k >= step && getComp(stats[(k - step) * 7u + 1u], r) > 1e-12f) {
                        u = k - step;
                        break;
                    }
                }
            }
            usedSlice[k] = u;
        }

        for (uint32_t k = 0; k < kEmulsionLevels; ++k) {
            const uint32_t uk = usedSlice[k];
            float varK = 0.0f, m3K = 0.0f, sim48 = 0.0f, covK = 0.0f, varN = 0.0f;
            float var48Half = 0.0f, var48Next = 0.0f, cov48Half = 0.0f;
            const uint32_t kNext = std::min(k + 1u, kEmulsionLevels - 1u);
            const uint32_t uNext = usedSlice[kNext];
            if (isMono) {
                // Pool statistics across all 4 independent monochrome silver banks for 2x tighter calibration!
                float v48Sum = 0.0f;
                for (uint32_t bank = 0u; bank < 4u; ++bank) {
                    varK      += std::max(getComp(stats[uk * 7u + 1u], bank), 0.0f) * 0.25f;
                    m3K       += getComp(stats[uk * 7u + 2u], bank) * 0.25f;
                    var48Half += std::max(getComp(stats[uk * 7u + 4u], bank), 0.0f) * 0.25f;
                    var48Next += std::max(getComp(stats[uNext * 7u + 4u], bank), 0.0f) * 0.25f;
                    cov48Half += getComp(stats[uk * 7u + 5u], bank) * 0.25f;
                    const float s48 = fine.sim_sigma48[bank][uk];
                    v48Sum    += s48 * s48 * 0.25f;
                    varN      += std::max(getComp(stats[uNext * 7u + 1u], bank), 0.0f) * 0.25f;
                    covK      += getComp(stats[uk * 7u + 3u], bank) * 0.25f;
                }
                sim48 = (var48Half > 1e-14f)
                    ? (std::sqrt(2.0f * var48Half) * kPeriodicAndHex48Factor)
                    : std::sqrt(std::max(v48Sum, 0.0f));
            } else {
                varK      = std::max(getComp(stats[uk * 7u + 1u], r), 0.0f);
                m3K       = getComp(stats[uk * 7u + 2u], r);
                var48Half = std::max(getComp(stats[uk * 7u + 4u], r), 0.0f);
                var48Next = std::max(getComp(stats[uNext * 7u + 4u], r), 0.0f);
                cov48Half = getComp(stats[uk * 7u + 5u], r);
                sim48     = (var48Half > 1e-14f)
                    ? (std::sqrt(2.0f * var48Half) * kPeriodicAndHex48Factor)
                    : fine.sim_sigma48[r][uk];
                varN      = std::max(getComp(stats[uNext * 7u + 1u], r), 0.0f);
                covK      = getComp(stats[uk * 7u + 3u], r);
            }
            const float tgt48 = fine.emulsion.records[r].target_sigma48[k];

            float sigFull = 0.0f;
            float r48 = 0.0f;
            if (varK > 1e-12f && sim48 > 1e-6f) {
                r48 = sim48 / std::sqrt(2.0f * varK);
                if (tgt48 > 0.0f) {
                    sigFull = tgt48 / r48;
                }
            }

            float skewHalf = 0.0f;
            if (varK > 1e-12f) {
                skewHalf = std::clamp(m3K / std::pow(varK, 1.5f), -2.5f, 2.5f);
            }

            float rhoNext = 1.0f;
            if (uk != uNext && uNext == uk + 1u) {
                if (var48Half > 1e-14f && var48Next > 1e-14f) {
                    rhoNext = std::clamp(cov48Half / std::sqrt(var48Half * var48Next), -0.5f, 1.0f);
                } else if (varK > 1e-12f && varN > 1e-12f) {
                    rhoNext = std::clamp(covK / std::sqrt(varK * varN), -0.5f, 1.0f);
                }
            }

            out_atlas.sigma_full[r][k] = sigFull;
            grainTable[r * kEmulsionLevels + k] = Float4{sigFull, rhoNext, skewHalf, r48};
        }
    }

    // Store empirical finite-tile 48 um cross-channel correlations (RG, GB, RB) in entries [64..79]
    // so inter-record luma correlation mixing accounts for exact single-tile cross-channel covariance.
    if (!isMono && numRecords >= 3u) {
        for (uint32_t k = 0; k < kEmulsionLevels; ++k) {
            const uint32_t uR = usedSlices[0][k];
            const uint32_t uG = usedSlices[1][k];
            const uint32_t uB = usedSlices[2][k];
            float cRG = 0.0f, cGB = 0.0f, cRB = 0.0f;
            if (uR == uG) {
                const float vR = std::max(getComp(stats[uR * 7u + 4u], 0u), 0.0f);
                const float vG = std::max(getComp(stats[uR * 7u + 4u], 1u), 0.0f);
                if (vR > 1e-14f && vG > 1e-14f) {
                    cRG = std::clamp(stats[uR * 7u + 6u].x / std::sqrt(vR * vG), -0.5f, 0.5f);
                }
            }
            if (uG == uB) {
                const float vG = std::max(getComp(stats[uG * 7u + 4u], 1u), 0.0f);
                const float vB = std::max(getComp(stats[uG * 7u + 4u], 2u), 0.0f);
                if (vG > 1e-14f && vB > 1e-14f) {
                    cGB = std::clamp(stats[uG * 7u + 6u].y / std::sqrt(vG * vB), -0.5f, 0.5f);
                }
            }
            if (uR == uB) {
                const float vR = std::max(getComp(stats[uR * 7u + 4u], 0u), 0.0f);
                const float vB = std::max(getComp(stats[uR * 7u + 4u], 2u), 0.0f);
                if (vR > 1e-14f && vB > 1e-14f) {
                    cRB = std::clamp(stats[uR * 7u + 6u].z / std::sqrt(vR * vB), -0.5f, 0.5f);
                }
            }
            grainTable[4u * kEmulsionLevels + k] = Float4{cRG, cGB, cRB, 0.0f};
        }
    }

    if (!device_.uploadBuffer(table_buf,
                              std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(grainTable.data()),
                                                       grainTable.size() * sizeof(Float4)))) {
        device_.destroyTexture(pitch_atlas);
        device_.destroyBuffer(table_buf);
        return false;
    }

    ++pitch_builds_;
    return true;
}

std::optional<PitchGrainAtlas> EmulsionGrainEngine::preparePitchAtlas(const EmulsionGrainRequest& req) {
    if (!req.stock) return std::nullopt;
    std::lock_guard<std::mutex> lk(mtx_);
    if (!ensurePipelines(false)) return std::nullopt;

    const float pxPerMMX = std::max(req.px_per_mm_x, 0.5f);
    const float pxPerMMY = std::max(req.px_per_mm_y, 0.5f);
    const float sizeScale = std::clamp(req.grain_size_scale, 0.25f, 8.0f);

    // Effective physical footprint in um on the canonical 1.0x fine emulsion tile.
    const float rawFootX_um = (1000.0f / pxPerMMX) / sizeScale;
    const float rawFootY_um = (1000.0f / pxPerMMY) / sizeScale;

    // Cap direct periodic convolution aperture at 128 um (1/3 of tile) and scale ultra-coarse thumbnails cleanly.
    const float maxFoot = std::max(rawFootX_um, rawFootY_um);
    const float maxApUm = kMaxApMM * 1000.0f;
    float effFootX = rawFootX_um;
    float effFootY = rawFootY_um;
    float coarseScale = 1.0f;
    if (maxFoot > maxApUm) {
        const float shrink = maxApUm / maxFoot;
        effFootX *= shrink;
        effFootY *= shrink;
        coarseScale = shrink; // 2D area grows by 1/shrink^2 -> RMS drops linearly by shrink!
    }

    const uint64_t fKey = hashFineKey(req);
    const uint64_t pKey = hashPitchKey(fKey, effFootX, effFootY, req.grain_softness, *req.stock);

    // Fast path: Pitch Cache hit -> ZERO GPU work, ZERO allocations!
    for (auto it = pitch_lru_.begin(); it != pitch_lru_.end(); ++it) {
        if (it->key == pKey) {
            pitch_lru_.splice(pitch_lru_.begin(), pitch_lru_, it);
            PitchGrainAtlas out = pitch_lru_.front().atlas;
            out.fine_cache_hit  = true;
            out.pitch_cache_hit = true;
            out.build_gpu_ms    = 0.0;
            return out;
        }
    }

    // Need Fine Emulsion Atlas (cached per stock, or ~15 ms GPU synthesis on first encounter).
    bool fineHit = false;
    FineEntry* fine = getOrBuildFine(req, fineHit);
    if (!fine) return std::nullopt;

    // Evict unpinned pitch entries BEFORE allocating new pitch scratch so peak VRAM stays bounded
    // without destroying an atlas currently pinned by a live StreamSession!
    evictUnpinnedPitchLocked(pitchAtlasBytes(pitchGridSide(effFootX, effFootY)));

    PitchEntry pe{};
    pe.key = pKey;
    pe.thumbnail = std::min(effFootX, effFootY) >= kThumbnailFootUm;
    if (!buildPitchAtlas(*fine, effFootX, effFootY, req.grain_softness, coarseScale, pe.atlas)) {
        return std::nullopt;
    }

    pe.atlas.fine_cache_hit  = fineHit;
    pe.atlas.pitch_cache_hit = false;
    if (!fineHit) {
        pe.atlas.build_gpu_ms += fine->build_gpu_ms;
    }

    pitch_lru_.push_front(pe);
    return pitch_lru_.front().atlas;
}

} // namespace film::grain
