#include "film/graph/light_leak.hpp"
#include "film/graph/gpu_params.hpp"

#include <cmath>
#include <cstring>

namespace film::graph {

using namespace film::compute;

namespace {

// Uniform block of upstream_expose_leak: the ordinary block followed by the leak.
struct alignas(16) UpstreamExposeLeakParamsGPU {
    UpstreamExposeParamsGPU base{};
    LightLeakParamsGPU      leak{};
};
static_assert(sizeof(UpstreamExposeLeakParamsGPU) == 624, "UpstreamExposeLeakParamsGPU layout mismatch");

bool allFinite(const float* v, size_t n) noexcept {
    for (size_t i = 0; i < n; ++i) {
        if (!std::isfinite(v[i])) return false;
    }
    return true;
}

} // namespace

bool validateLightLeak(const LightLeakParamsGPU& leak, bool& active, std::string& err) {
    active = false;
    err.clear();
    const float* floats[] = {leak.weights, leak.depths, leak.frame, leak.gap, leak.lips, leak.window};
    for (const float* v : floats) {
        if (!allFinite(v, 4)) { err = "light_leak: NaN or infinite value"; return false; }
    }
    if (!allFinite(leak.legendre, 32) || !allFinite(leak.stripes, kLightLeakMaxStripes)) {
        err = "light_leak: NaN or infinite value";
        return false;
    }
    if (leak.mode[0] > 2u || leak.mode[1] > 1u || leak.mode[2] > kLightLeakMaxStripes) {
        err = "light_leak: mode must be (source 0..2, horizontal 0..1, stripes 0..48)";
        return false;
    }
    if (!(leak.frame[0] > 0.0f) || !(leak.frame[1] > 0.0f) || !(leak.frame[3] >= 1.0f)) {
        err = "light_leak: frame size must be positive and the support index at least 1";
        return false;
    }
    if (leak.weights[0] < 0.0f || leak.weights[1] < 0.0f || leak.weights[2] < 0.0f || leak.weights[3] < 0.0f) {
        err = "light_leak: weights must not be negative";
        return false;
    }
    if (leak.window[2] < 0.0f || leak.window[3] < 0.0f) {
        err = "light_leak: window width and height must not be negative";
        return false;
    }
    if (leak.mode[0] <= 1u) {
        if (leak.gap[0] != 0.0f && leak.gap[0] != 1.0f && leak.gap[0] != 2.0f && leak.gap[0] != 3.0f) {
            err = "light_leak: gap side must be 0, 1, 2 or 3";
            return false;
        }
        if (!(leak.gap[2] > 0.0f) || !(leak.gap[3] > 0.0f)) {
            err = "light_leak: gap half opening and distance must be positive";
            return false;
        }
    } else if (!(leak.lips[1] > 0.0f) || leak.lips[2] < 0.0f) {
        err = "light_leak: lips spread must be positive and the first turn not negative";
        return false;
    }
    const bool anyLight = leak.weights[0] > 0.0f || leak.weights[1] > 0.0f || leak.weights[2] > 0.0f;
    active = anyLight && (leak.mode[0] <= 1u || leak.mode[2] > 0u);
    return true;
}

uint64_t hashLightLeak(const std::optional<LightLeakParamsGPU>& leak, uint64_t h) noexcept {
    if (!leak) return h;
    // FNV-1a over the block, tagged so a leak can never collide with the bare key.
    h ^= 0x4C45414B4C454B31ull;
    h *= 1099511628211ull;
    unsigned char bytes[sizeof(LightLeakParamsGPU)];
    std::memcpy(bytes, &*leak, sizeof(bytes));
    for (unsigned char b : bytes) {
        h ^= b;
        h *= 1099511628211ull;
    }
    return h;
}

void LightLeakStage::Pass::dispatch(IGpuCommandEncoder& enc,
                                    const UpstreamExposeParamsGPU& up,
                                    GpuTextureHandle scene_tex,
                                    GpuTextureHandle exposure_lut,
                                    GpuTextureHandle exposure_out) const
{
    if (!pso_.valid()) return;
    UpstreamExposeLeakParamsGPU lp{};
    lp.base = up;
    lp.leak = leak_;
    // Inline bytes are copied when the dispatch is encoded, so `lp` may die with this call.
    BufferBinding  bufs[1] = {BufferBinding::inlineBytes(&lp, sizeof(lp))};
    TextureBinding texs[3] = {{scene_tex}, {exposure_lut}, {exposure_out}};
    enc.dispatchCompute(pso_, {bufs, texs, {}}, up.width, up.height, 1, 16, 16, 1);
}

bool LightLeakStage::prepare(const std::optional<LightLeakParamsGPU>& leak, Pass& out_pass) {
    out_pass = Pass{};
    if (!leak) return true;
    std::lock_guard<std::mutex> lk(mtx_);
    if (!pso_.valid()) {
        pso_ = device_.createComputePipeline("upstream_expose_leak", "upstreamExposeLeak", false);
        if (!pso_.valid()) return false;
    }
    out_pass.pso_  = pso_;
    out_pass.leak_ = *leak;
    return true;
}

} // namespace film::graph
