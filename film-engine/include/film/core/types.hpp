#pragma once
// Canonical Core Data Contract (§3.4 of modular_film_engine_architecture.md v4.2)
// Unites FilmSimulator, FilmScanner, and multi-generation optical intermediates at DevelopedFilm.

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <memory>
#include <optional>
#include <string>

namespace film::core {

constexpr uint32_t kSpectralBands  = 81;    // 380 .. 780 nm
constexpr float    kSpectralMinNm  = 380.0f;
constexpr float    kSpectralStepNm = 5.0f;

using Spectrum81 = std::array<float, kSpectralBands>;

enum class FilmPolarity  : uint8_t { Negative = 0, Positive = 1 };
enum class DensityLayout : uint8_t { MonoSilver = 1, ColorCMY = 3, ColorCMY_Silver = 4 };
enum class DensityFormat : uint8_t { Uint16Scaled = 0, Float32 = 1 };

// Exact-zero RGBA16Uint density packing ([-0.34, 4.76] D, span 5.10 D, 65535 / 15 = 4369 exact integer!)
// Guarantees pack(0.0f) == 4369u and unpack(4369u) == +0.0f exact IEEE-754 zero.
struct DensityEncoding {
    DensityFormat format    = DensityFormat::Uint16Scaled;
    float         bias_d    = -0.34f;
    float         span_d    =  5.10f;
    int32_t       zero_code =  4369;

    uint16_t packUint16(float density) const noexcept {
        if (std::isnan(density)) {
            return static_cast<uint16_t>(std::clamp(zero_code, 0, 65535));
        }
        if (density <= bias_d) return 0u;
        if (density >= bias_d + span_d) return 65535u;
        float code = std::round(density * (65535.0f / span_d)) + static_cast<float>(zero_code);
        float clamped = std::clamp(code, 0.0f, 65535.0f);
        return static_cast<uint16_t>(clamped);
    }

    constexpr float unpackUint16(uint16_t code) const noexcept {
        return static_cast<float>(static_cast<int32_t>(code) - zero_code) * (span_d / 65535.0f);
    }
};

// Solver-only policy metadata; NEVER bound to or read by output shaders.
enum class ExposureReference : uint8_t {
    KnownCalibrated     = 0, // Use FilmMaterial::nominal_midgrey_d as fixed aim by default
    UnknownUncalibrated = 1  // Meter from proxy FilmStats / RollFilmStats (e.g. physical scan)
};

struct SpatialDomain {
    uint32_t full_width_px  = 0;
    uint32_t full_height_px = 0;
    uint32_t roi_x          = 0;
    uint32_t roi_y          = 0;
    uint32_t roi_w          = 0;
    uint32_t roi_h          = 0;
    float    gate_width_mm  = 36.0f;
    float    gate_height_mm = 24.0f;
    float    px_per_mm_x    = 0.0f;
    float    px_per_mm_y    = 0.0f;
};

struct FilmMaterial {
    uint64_t      content_hash = 0;
    std::string   id;
    FilmPolarity  polarity     = FilmPolarity::Negative;
    DensityLayout layout       = DensityLayout::ColorCMY;

    Spectrum81                base_mask_spectrum{}; // D_base(lambda): base + orange mask + spent fog
    std::array<Spectrum81, 4> unit_dyes{};          // Signed net spectra (dye - depleted coupler), peak = 1.0 D
    std::array<float, 4>      callier_q{1.0f, 1.0f, 1.0f, 1.0f};
    std::array<float, 4>      nominal_midgrey_d{};  // Single source of truth for 18% grey analytical net D
    std::array<float, 4>      nominal_dmax{3.5f, 3.5f, 3.5f, 3.5f};
    float                     nominal_midtone_gamma = 0.0f; // Unpushed analytical midtone slope |dD/dlogH| at 0 +/- 1 EV
    bool                      curves_are_status_a   = false; // True => developed density is net Status A; unmix in 3D inside viewing LUT
};

// Compact per-channel missing sub-pixel grain variance table (clump + mottle summed)
// indexed over [0, nominal_dmax]. Inactive at 1:1 export or nominal fine-grain stocks (DeltaSigma < 0.03 D).
struct MissingGrainVarianceTable {
    bool                                  active = false;
    std::array<std::array<float, 16>, 3>  var_by_density{};
    float                                 luma_corr_share = 0.60f;
};

// Opaque GPU texture handle (populated by FilmCompute in Phase 1A)
struct TextureHandle {
    uint64_t id = 0;
    constexpr bool valid() const noexcept { return id != 0; }
};

struct DevelopedFilm {
    TextureHandle                       density_tex;
    DensityEncoding                     encoding;
    std::optional<TextureHandle>        valid_mask_tex;
    std::shared_ptr<const FilmMaterial> material;
    SpatialDomain                       domain;
    ExposureReference                   exposure_ref = ExposureReference::KnownCalibrated;
    MissingGrainVarianceTable           missing_grain_var;
    uint64_t                            frame_seed = 0;
    uint64_t                            graph_hash = 0;
};

} // namespace film::core
