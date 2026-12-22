#pragma once
// A movie decoder's frame read on the GPU: its planes become the linear Rec.2020 scene every film
// stage takes (MovieInput.slang), so a playing frame never goes through floats on the CPU. With no
// film, or for an HDR display, its light goes to the display through a table (MovieDisplay.slang).
//
// Nothing here runs, and no pipeline, buffer or texture exists, until a movie's frame is written.

#include "film/compute/backend.hpp"

#include <array>
#include <cstdint>
#include <mutex>
#include <span>
#include <string>
#include <vector>

namespace film::graph {

inline constexpr uint32_t kMovieCurveMaxEntries = 4096u;

struct MovieFrame {
    // Luma, then Cb/Cr interleaved or Cb and Cr apart; or packed R'G'B'A codes in the first alone.
    const uint8_t* planes[3]  = {nullptr, nullptr, nullptr};
    uint32_t       strides[3] = {0u, 0u, 0u};
    uint32_t       width = 0u, height = 0u;
    uint32_t       chroma_width = 0u, chroma_height = 0u; // 0 for packed codes
    uint32_t       bytes_per_sample = 1u;                 // 1 or 2
    bool           chroma_centred_x = false, chroma_centred_y = false; // else on the first pixel it covers

    float uv_x[3] = {1.0f, 0.0f, 0.0f}; // source u of an output pixel's (u, v, 1), and v
    float uv_y[3] = {0.0f, 1.0f, 0.0f};

    float to_signal[12] = {}; // rows R', G', B' over the planes' normalised (Y, Cb, Cr, 1)
    std::span<const float> curve; // the signal's light, even steps from curve_first to curve_last
    float curve_first = 0.0f, curve_last = 1.0f;
    float to_linear[9] = {1, 0, 0, 0, 1, 0, 0, 0, 1};
    bool  clip = false; // to 0...1 between the two matrices
    float to_scene[9] = {1, 0, 0, 0, 1, 0, 0, 0, 1};
    float ootf_exponent = 0.0f; // of an inverse OOTF on the scene's luminance; 0 for none
};

class MovieStage {
public:
    explicit MovieStage(compute::IGpuDevice& device) noexcept : device_(device) {}
    ~MovieStage();

    MovieStage(const MovieStage&) = delete;
    MovieStage& operator=(const MovieStage&) = delete;

    // Reads `frame` into `scene` (RGBA16Float with storage use) at the scene's size. The planes are
    // copied before this returns; the GPU's work is left running, ahead of anything submitted later.
    // Two frames may be on their way at once.
    bool write(const MovieFrame& frame, compute::GpuTextureHandle scene, std::string& err);

    // `light` through `matrix` and `curve` into `out`: RGBA8Unorm or RGBA16Float, with storage use.
    // `curve` holds RGB triplets, even in the square root of the light, up to `peak`. Left running,
    // as `write`.
    bool display(compute::GpuTextureHandle light, const float matrix[9], std::span<const float> curve,
                 float peak, compute::GpuTextureHandle out, std::string& err);

    void trim();

private:
    struct Plane {
        compute::GpuTextureHandle texture{};
        compute::GpuBufferHandle  buffer{};
        uint64_t                  buffer_bytes = 0;
        uint32_t                  width = 0, height = 0;
        compute::PixelFormat      format = compute::PixelFormat::R8Unorm;
    };
    struct Curve {
        compute::GpuTextureHandle texture{};
        std::vector<float>        values;
    };

    bool stage(Plane& plane, uint32_t width, uint32_t height, compute::PixelFormat format,
               std::span<const uint8_t> data);
    bool stageCurve(Curve& curve, std::span<const float> values, uint32_t channels);
    void release(Plane& plane);

    compute::IGpuDevice&              device_;
    std::mutex                        mtx_;
    compute::GpuComputePipelineHandle input_{}, display_{}, display_hdr_{};
    compute::GpuSamplerHandle         sampler_{};
    std::array<std::array<Plane, 2>, 2> slots_{};
    uint32_t                          next_ = 0;
    Curve                             transfer_{}, delivery_{};
    std::vector<uint8_t>              interleaved_;
};

} // namespace film::graph
