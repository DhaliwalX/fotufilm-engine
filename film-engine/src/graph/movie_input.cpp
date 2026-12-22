#include "film/graph/movie_input.hpp"

#include <algorithm>
#include <cmath>
#include <cstring>

namespace film::graph {

using namespace film::compute;

namespace {

struct alignas(16) MovieInputParamsGPU {
    uint32_t size[4]      = {};
    uint32_t taps[4]      = {};
    float    uv_x[4]      = {};
    float    uv_y[4]      = {};
    float    chroma_uv[4] = {};
    float    signal[3][4] = {};
    float    curve[4]     = {};
    float    linear[3][4] = {};
    float    scene[3][4]  = {};
};
static_assert(sizeof(MovieInputParamsGPU) == 240, "MovieInputParamsGPU layout mismatch");

struct alignas(16) MovieDisplayParamsGPU {
    uint32_t size[4]    = {};
    float    rows[3][4] = {};
};
static_assert(sizeof(MovieDisplayParamsGPU) == 64, "MovieDisplayParamsGPU layout mismatch");

/// How many bilinear reads cover `pixels` of the source across one output pixel: each spans two.
uint32_t reads(float pixels) noexcept {
    if (!(pixels > 1.001f)) return 1u;
    return std::clamp(static_cast<uint32_t>(std::ceil(pixels * 0.5f - 0.001f)), 2u, 16u);
}

template <typename Sample>
void interleave(const MovieFrame& f, std::vector<uint8_t>& out) {
    out.resize(size_t{f.chroma_width} * f.chroma_height * 2u * sizeof(Sample));
    auto* to = reinterpret_cast<Sample*>(out.data());
    for (uint32_t y = 0; y < f.chroma_height; ++y, to += size_t{f.chroma_width} * 2u) {
        const auto* cb = reinterpret_cast<const Sample*>(f.planes[1] + size_t{y} * f.strides[1]);
        const auto* cr = reinterpret_cast<const Sample*>(f.planes[2] + size_t{y} * f.strides[2]);
        for (uint32_t x = 0; x < f.chroma_width; ++x) {
            to[2u * x]      = cb[x];
            to[2u * x + 1u] = cr[x];
        }
    }
}

} // namespace

MovieStage::~MovieStage() {
    trim();
    if (sampler_.valid()) device_.destroySampler(sampler_);
}

void MovieStage::release(Plane& plane) {
    if (plane.texture.valid()) device_.destroyTexture(plane.texture);
    if (plane.buffer.valid()) device_.destroyBuffer(plane.buffer);
    plane = Plane{};
}

void MovieStage::trim() {
    std::lock_guard<std::mutex> lk(mtx_);
    for (auto& slot : slots_) for (auto& plane : slot) release(plane);
    for (Curve* curve : {&transfer_, &delivery_}) {
        if (curve->texture.valid()) device_.destroyTexture(curve->texture);
        *curve = Curve{};
    }
    interleaved_ = {};
}

bool MovieStage::stage(Plane& plane, uint32_t width, uint32_t height, PixelFormat format,
                       std::span<const uint8_t> data) {
    if (plane.width != width || plane.height != height || plane.format != format || !plane.texture.valid()) {
        release(plane);
        plane.texture = device_.createTexture({width, height, 1, format, TextureDim::Tex2D,
                                               TextureUsage::Sampled | TextureUsage::CopyDst, "MoviePlane"});
        if (!plane.texture.valid()) return false;
        plane.width = width;
        plane.height = height;
        plane.format = format;
    }
    if (plane.buffer_bytes < data.size()) {
        if (plane.buffer.valid()) device_.destroyBuffer(plane.buffer);
        plane.buffer_bytes = (data.size() + 3u) & ~size_t{3u};
        plane.buffer = device_.createBuffer({plane.buffer_bytes, BufferUsage::CopySrc | BufferUsage::CopyDst, "MoviePlaneUpload"});
        if (!plane.buffer.valid()) { plane.buffer_bytes = 0; return false; }
    }
    return device_.uploadBuffer(plane.buffer, data);
}

bool MovieStage::stageCurve(Curve& curve, std::span<const float> values, uint32_t channels) {
    if (curve.texture.valid() && std::equal(values.begin(), values.end(), curve.values.begin(), curve.values.end())) return true;
    const uint32_t entries = static_cast<uint32_t>(values.size()) / channels;
    // Half floats carry a curve's light to a part in two thousand, and every GPU filters them.
    std::vector<uint16_t> texels(size_t{entries} * 4u, 0u);
    const auto half = [](float v) -> uint16_t {
        v = std::clamp(std::isfinite(v) ? v : 0.0f, -65504.0f, 65504.0f);
        uint32_t bits;
        std::memcpy(&bits, &v, sizeof(bits));
        const uint32_t sign = (bits >> 16) & 0x8000u;
        const float magnitude = std::fabs(v);
        if (magnitude < 6.103515625e-5f) // subnormal: steps of 2^-24
            return static_cast<uint16_t>(sign | static_cast<uint32_t>(std::lround(magnitude * 16777216.0f)));
        uint32_t m;
        std::memcpy(&m, &magnitude, sizeof(m));
        return static_cast<uint16_t>(sign | ((m - 0x38000000u + 0x1000u) >> 13));
    };
    for (uint32_t i = 0; i < entries; ++i)
        for (uint32_t c = 0; c < channels; ++c) texels[size_t{i} * 4u + c] = half(values[size_t{i} * channels + c]);
    if (curve.texture.valid()) device_.destroyTexture(curve.texture);
    curve.values.clear();
    curve.texture = device_.createTexture({entries, 1, 1, PixelFormat::RGBA16Float, TextureDim::Tex2D,
                                           TextureUsage::Sampled | TextureUsage::CopyDst, "MovieCurve"});
    if (!curve.texture.valid() ||
        !device_.uploadTexture2D(curve.texture, {reinterpret_cast<const uint8_t*>(texels.data()), texels.size() * 2u}, entries * 8u))
        return false;
    curve.values.assign(values.begin(), values.end());
    return true;
}

bool MovieStage::write(const MovieFrame& f, GpuTextureHandle scene, std::string& err) {
    const bool packed = f.chroma_width == 0u;
    const uint32_t luma_bpp = packed ? 4u : f.bytes_per_sample;
    const bool apart = !packed && f.planes[2] != nullptr;
    const TextureDesc out = device_.textureDesc(scene);
    if (!f.planes[0] || !f.width || !f.height || (packed ? f.bytes_per_sample != 1u : (f.bytes_per_sample != 1u && f.bytes_per_sample != 2u)) ||
        f.strides[0] < f.width * luma_bpp || f.strides[0] % luma_bpp != 0u ||
        (!packed && (!f.planes[1] || !f.chroma_height || f.strides[1] < f.chroma_width * f.bytes_per_sample * (apart ? 1u : 2u) ||
                     f.strides[1] % (f.bytes_per_sample * (apart ? 1u : 2u)) != 0u)) ||
        (apart && (f.strides[2] < f.chroma_width * f.bytes_per_sample || f.strides[2] % f.bytes_per_sample != 0u)) ||
        f.curve.size() < 2u || f.curve.size() > kMovieCurveMaxEntries || !(f.curve_last > f.curve_first)) {
        err = "the movie frame is malformed";
        return false;
    }
    if (out.width == 0u || out.height == 0u || out.format != PixelFormat::RGBA16Float || !hasUsage(out.usage, TextureUsage::Storage)) {
        err = "a movie frame needs an RGBA16F scene with storage use";
        return false;
    }

    std::lock_guard<std::mutex> lk(mtx_);
    if (!input_.valid()) input_ = device_.createComputePipeline("movie_input", "movieInput", false);
    if (!sampler_.valid()) sampler_ = device_.createSampler({true, true});
    if (!input_.valid() || !sampler_.valid()) { err = "the movie input pipeline is unavailable"; return false; }

    auto& slot = slots_[next_++ % slots_.size()];
    const bool wide = f.bytes_per_sample == 2u;
    const PixelFormat luma_format = packed ? PixelFormat::RGBA8Unorm : wide ? PixelFormat::R16Unorm : PixelFormat::R8Unorm;
    // The last row may end at its last pixel.
    const auto bytes = [](uint32_t stride, uint32_t height, uint32_t row) { return size_t{stride} * (height - 1u) + row; };
    if (!stage(slot[0], f.width, f.height, luma_format, {f.planes[0], bytes(f.strides[0], f.height, f.width * luma_bpp)})) {
        err = "this GPU cannot take the movie's luma";
        return false;
    }
    uint32_t chroma_stride = f.strides[1];
    if (!packed) {
        const uint32_t row = f.chroma_width * f.bytes_per_sample * 2u;
        const uint8_t* chroma = f.planes[1];
        if (apart) {
            if (wide) interleave<uint16_t>(f, interleaved_);
            else interleave<uint8_t>(f, interleaved_);
            chroma = interleaved_.data();
            chroma_stride = row;
        }
        if (!stage(slot[1], f.chroma_width, f.chroma_height, wide ? PixelFormat::RG16Unorm : PixelFormat::RG8Unorm,
                   {chroma, bytes(chroma_stride, f.chroma_height, row)})) {
            err = "this GPU cannot take the movie's chroma";
            return false;
        }
    }
    if (!stageCurve(transfer_, f.curve, 1u)) { err = "the movie's transfer curve could not be uploaded"; return false; }

    MovieInputParamsGPU p{};
    p.size[0] = out.width;
    p.size[1] = out.height;
    p.size[2] = packed ? 1u : 0u;
    // How much of the source one output pixel covers, along its own two axes.
    const float across = std::hypot(f.uv_x[0] * float(f.width), f.uv_y[0] * float(f.height)) / float(out.width);
    const float down   = std::hypot(f.uv_x[1] * float(f.width), f.uv_y[1] * float(f.height)) / float(out.height);
    p.taps[0] = reads(across);
    p.taps[1] = reads(down);
    if (!packed) {
        p.taps[2] = reads(std::hypot(f.uv_x[0] * float(f.chroma_width), f.uv_y[0] * float(f.chroma_height)) / float(out.width));
        p.taps[3] = reads(std::hypot(f.uv_x[1] * float(f.chroma_width), f.uv_y[1] * float(f.chroma_height)) / float(out.height));
        const float sub_x = f.chroma_width < f.width ? 2.0f : 1.0f, sub_y = f.chroma_height < f.height ? 2.0f : 1.0f;
        p.chroma_uv[0] = float(f.width) / (sub_x * float(f.chroma_width));
        p.chroma_uv[1] = float(f.height) / (sub_y * float(f.chroma_height));
        // A sample on the first pixel it covers lies a quarter of itself before its texel's centre.
        p.chroma_uv[2] = (sub_x > 1.0f && !f.chroma_centred_x) ? 0.25f / float(f.chroma_width) : 0.0f;
        p.chroma_uv[3] = (sub_y > 1.0f && !f.chroma_centred_y) ? 0.25f / float(f.chroma_height) : 0.0f;
    }
    std::memcpy(p.uv_x, f.uv_x, sizeof(f.uv_x));
    std::memcpy(p.uv_y, f.uv_y, sizeof(f.uv_y));
    std::memcpy(p.signal, f.to_signal, sizeof(f.to_signal));
    p.curve[0] = f.curve_first;
    p.curve[1] = 1.0f / (f.curve_last - f.curve_first);
    p.curve[2] = float(f.curve.size());
    for (int row = 0; row < 3; ++row)
        for (int c = 0; c < 3; ++c) {
            p.linear[row][c] = f.to_linear[row * 3 + c];
            p.scene[row][c]  = f.to_scene[row * 3 + c];
        }
    p.scene[0][3] = f.clip ? 1.0f : 0.0f;
    p.scene[1][3] = f.ootf_exponent;

    const bool ok = device_.submitOnQueue(nullptr, false, [&](IGpuCommandEncoder& enc) {
        enc.copyBufferToTexture2D(slot[0].buffer, 0, f.strides[0], slot[0].texture, f.width, f.height);
        if (!packed) enc.copyBufferToTexture2D(slot[1].buffer, 0, chroma_stride, slot[1].texture, f.chroma_width, f.chroma_height);
        BufferBinding  b[1] = {BufferBinding::inlineBytes(&p, sizeof(p))};
        TextureBinding t[4] = {{slot[0].texture}, {packed ? slot[0].texture : slot[1].texture}, {transfer_.texture}, {scene}};
        SamplerBinding s[1] = {{sampler_}};
        enc.dispatchCompute(input_, {b, t, s}, out.width, out.height, 1, 16, 16, 1);
    });
    if (!ok) err = "the movie frame could not be read on the GPU";
    return ok;
}

bool MovieStage::display(GpuTextureHandle light, const float matrix[9], std::span<const float> curve,
                         float peak, GpuTextureHandle target, std::string& err) {
    const TextureDesc in = device_.textureDesc(light), out = device_.textureDesc(target);
    const bool hdr = out.format == PixelFormat::RGBA16Float;
    if (in.width == 0u || in.width != out.width || in.height != out.height || (!hdr && out.format != PixelFormat::RGBA8Unorm) ||
        !hasUsage(out.usage, TextureUsage::Storage) || !(peak > 0.0f) || curve.size() % 3u != 0u ||
        curve.size() < 6u || curve.size() > size_t{kMovieCurveMaxEntries} * 3u) {
        err = "the movie display pass was given malformed light, table or target";
        return false;
    }
    std::lock_guard<std::mutex> lk(mtx_);
    auto& pipeline = hdr ? display_hdr_ : display_;
    if (!pipeline.valid()) pipeline = device_.createComputePipeline(hdr ? "movie_display_hdr" : "movie_display", "movieDisplay", false);
    if (!sampler_.valid()) sampler_ = device_.createSampler({true, true});
    if (!pipeline.valid() || !sampler_.valid() || !stageCurve(delivery_, curve, 3u)) {
        err = "the movie display pipeline is unavailable";
        return false;
    }
    MovieDisplayParamsGPU p{};
    p.size[0] = in.width;
    p.size[1] = in.height;
    for (int row = 0; row < 3; ++row)
        for (int c = 0; c < 3; ++c) p.rows[row][c] = matrix[row * 3 + c];
    p.rows[0][3] = peak;
    p.rows[1][3] = float(curve.size() / 3u);
    const bool ok = device_.submitOnQueue(nullptr, false, [&](IGpuCommandEncoder& enc) {
        BufferBinding  b[1] = {BufferBinding::inlineBytes(&p, sizeof(p))};
        TextureBinding t[3] = {{light}, {delivery_.texture}, {target}};
        SamplerBinding s[1] = {{sampler_}};
        enc.dispatchCompute(pipeline, {b, t, s}, in.width, in.height, 1, 16, 16, 1);
    });
    if (!ok) err = "the movie frame could not be encoded for the display";
    return ok;
}

} // namespace film::graph
