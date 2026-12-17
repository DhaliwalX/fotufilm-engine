#pragma once
// Light leak: light that reaches the film by a path other than the lens (a gap in the camera back or
// front, or a 135 cassette's lips), added to the per-layer exposure inside the exposure stage.
//
// The physical model and its CPU reference live in the Swift package (FotufilmCore, LightLeak.swift:
// `LightLeak.exposure` is the reference, `LightLeak.metalParameters` / `vogelBlock` resolve a leak for a
// stock, a scene light and a frame into the block below). This engine does not resolve leaks itself; it
// evaluates the resolved block per pixel in UpstreamExpose.slang (variant `upstream_expose_leak`).
//
// With no leak set nothing here runs: the pipeline is created on first use, no texture or buffer exists,
// and every render dispatches the ordinary `upstream_expose` pipeline with the ordinary uniform block.

#include "film/compute/backend.hpp"

#include <cstdint>
#include <mutex>
#include <optional>
#include <string>

namespace film::graph {

struct UpstreamExposeParamsGPU; // gpu_params.hpp

inline constexpr uint32_t kLightLeakMaxStripes = 48u;

// The resolved leak, in the layout of ff_light_leak_t (film_capi.h) and of the Swift
// `LightLeak.vogelBlock`: 108 32-bit values, 432 bytes.
struct alignas(16) LightLeakParamsGPU {
    float    weights[4]  = {0.0f, 0.0f, 0.0f, 0.0f}; // Record exposure where the leak is brightest: R, G, B, donor
    float    depths[4]   = {0.0f, 0.0f, 0.0f, 0.0f}; // Optical depth from the back per record; < 0 => unreachable
    float    frame[4]    = {0.0f, 0.0f, 0.0f, 0.0f}; // Frame width mm, height mm, mm per pixel, support index
    float    gap[4]      = {0.0f, 0.0f, 0.0f, 0.0f}; // Side (0 top .. 3 left), centre mm, half opening mm, distance mm
    uint32_t mode[4]     = {0u, 0u, 0u, 0u};         // Source (0 back, 1 front, 2 lips), along-is-horizontal, stripes, 0
    float    lips[4]     = {0.0f, 0.0f, 0.0f, 0.0f}; // Frame start along the roll mm, spread mm, first stripe's turn, 0
    float    legendre[32] = {};                      // 16 Gauss-Legendre (node, weight) pairs on [-1, 1]
    float    stripes[kLightLeakMaxStripes] = {};     // Stripe positions along the roll, mm from frame 1's leading edge
    float    window[4]   = {0.0f, 0.0f, 0.0f, 0.0f}; // The input's rect on the frame (fractions); 0 width => whole frame
};
static_assert(sizeof(LightLeakParamsGPU) == 432, "LightLeakParamsGPU layout mismatch");

// Checks a caller's block. Returns false with `err` set when it is malformed (a non-finite value, an
// unknown source or side, a stripe count over 48, a frame that is not positive, a support index below 1,
// a negative weight, a negative window size). Sets `active` to whether it lays down any light: a block whose R, G and B weights are
// all 0, or a lips block without stripes, adds nothing and is treated as no leak.
bool validateLightLeak(const LightLeakParamsGPU& leak, bool& active, std::string& err);

// Folds a leak into an upstream cache key. Returns `h` untouched without one, so keys of renders without a
// leak are exactly what they were.
uint64_t hashLightLeak(const std::optional<LightLeakParamsGPU>& leak, uint64_t h) noexcept;

// GPU side of the stage: the upstream_expose_leak pipeline, created on first use.
class LightLeakStage {
public:
    explicit LightLeakStage(compute::IGpuDevice& device) noexcept : device_(device) {}

    LightLeakStage(const LightLeakStage&) = delete;
    LightLeakStage& operator=(const LightLeakStage&) = delete;

    // One prepared use. Inactive (the default) means "dispatch the ordinary pipeline".
    class Pass {
    public:
        bool active() const noexcept { return pso_.valid(); }

        // Dispatches upstream_expose_leak over up.width x up.height with the ordinary block `up` and the
        // leak inline. Texture order matches upstream_expose: scene, exposure LUT, exposure out.
        void dispatch(compute::IGpuCommandEncoder& enc,
                      const UpstreamExposeParamsGPU& up,
                      compute::GpuTextureHandle scene_tex,
                      compute::GpuTextureHandle exposure_lut,
                      compute::GpuTextureHandle exposure_out) const;

    private:
        friend class LightLeakStage;
        compute::GpuComputePipelineHandle pso_{};
        LightLeakParamsGPU                leak_{};
    };

    // Returns an inactive pass when `leak` is empty. Returns false only when a leak is set but its pipeline
    // cannot be created; the render must then fail rather than silently leave the light out.
    bool prepare(const std::optional<LightLeakParamsGPU>& leak, Pass& out_pass);

private:
    compute::IGpuDevice&              device_;
    std::mutex                        mtx_;
    compute::GpuComputePipelineHandle pso_{};
};

} // namespace film::graph
