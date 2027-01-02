#include "film/portrait/portrait_renderer.hpp"

#include "parallel.hpp"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstring>

namespace film::portrait {
namespace {

using namespace compute;

struct alignas(16) PortraitParamsGPU {
    uint32_t size[4], rays[4];
    float place[4], lens[4], opening[4], depth[4], scene[4];
    uint32_t tables[4];
    float flare[4], noise[4], levels[12][4];
    uint32_t ranges[14][4];
};
static_assert(sizeof(PortraitParamsGPU) == 576);
struct alignas(16) LayerParamsGPU { uint32_t from[4], to[4]; };

constexpr int kTangents = 256, kFlareRays = 52, kFlareEdge = 400, kTileRows = 256, kWhite = 65, kWhiteRows = 128, kWhiteRays = 13 * 64;
constexpr int kPass = 26;  // rays between two looks at the noise: every wavelength once even and once odd
// Noise a pixel may keep, times the root of its rays. It is under what that many rays placed at random leave.
constexpr double kNoise = .27;
constexpr double kSubmit = .025;  // seconds of one turn on the GPU, so the screen keeps its own

uint16_t half(float f) {
    uint32_t x; std::memcpy(&x, &f, 4);
    const uint32_t sign = (x >> 16) & 0x8000u; x &= 0x7fffffffu;
    if (x >= 0x477fe000u) return uint16_t(sign | (x > 0x7f800000u ? 0u : 0x7bffu));  // the largest half; not a number reads as 0
    if (x < 0x38800000u) { float a; std::memcpy(&a, &x, 4); return uint16_t(sign | uint32_t(std::lround(a * 16777216.f))); }
    return uint16_t(sign | ((x + 0x1000u - 0x38000000u) >> 13));
}

Large<uint16_t> halves(const Large<float>& in) {
    Large<uint16_t> out(in.size());
    parallelFor(int(in.size() / 4096 + 1), 8, [&](int a, int b) { for (size_t i = size_t(a) * 4096, e = std::min(in.size(), size_t(b) * 4096); i < e; ++i) out[i] = half(in[i]); });
    return out;
}

template <typename V> std::span<const uint8_t> bytes(const V& v) { return {reinterpret_cast<const uint8_t*>(v.data()), v.size() * sizeof(v[0])}; }

/// Frees what one call makes, however it ends.
struct Scope {
    IGpuDevice& device; std::vector<GpuTextureHandle> textures; std::vector<GpuBufferHandle> buffers;
    explicit Scope(IGpuDevice& d) : device(d) {}
    ~Scope() { for (auto t : textures) device.destroyTexture(t); for (auto b : buffers) device.destroyBuffer(b); }
    GpuTextureHandle texture(int w, int h, PixelFormat f, const char* label) {
        auto t = device.createTexture({uint32_t(w), uint32_t(h), 1, f, TextureDim::Tex2D, TextureUsage::Sampled | TextureUsage::Storage | TextureUsage::CopySrc | TextureUsage::CopyDst, label});
        if (t.valid()) textures.push_back(t);
        return t;
    }
    GpuBufferHandle buffer(uint64_t size, const char* label) {
        auto b = device.createBuffer({size, BufferUsage::Storage | BufferUsage::CopySrc | BufferUsage::CopyDst, label});
        if (b.valid()) buffers.push_back(b);
        return b;
    }
    template <typename T> GpuBufferHandle filled(const std::vector<T>& v, const char* label) {
        auto b = buffer(v.size() * sizeof(T), label);
        if (b.valid()) device.uploadBuffer(b, bytes(v));
        return b;
    }
};

} // namespace

PortraitRenderer::~PortraitRenderer() {
    release();
    if (linear_.valid()) device_.destroySampler(linear_);
}

void PortraitRenderer::release() {
    for (auto* t : {&front_.full, &front_.small, &back_.full, &back_.small, &depths_}) { if (t->valid()) device_.destroyTexture(*t); *t = {}; }
    if (ranges_.valid()) device_.destroyBuffer(ranges_);
    ranges_ = {}; width_ = height_ = 0; distances_ = {};
}

bool PortraitRenderer::pipelines(std::string& error) {
    if (halve_.valid()) return true;
    rays_    = device_.createComputePipeline("portrait_rays", "portraitRays");
    survey_  = device_.createComputePipeline("portrait_flare_survey", "portraitFlareSurvey");
    flare_   = device_.createComputePipeline("portrait_flare_rays", "portraitFlareRays");
    compose_ = device_.createComputePipeline("portrait_compose", "portraitCompose");
    halve_   = device_.createComputePipeline("portrait_halve", "portraitHalve");
    linear_  = device_.createSampler({});
    if (rays_.valid() && survey_.valid() && flare_.valid() && compose_.valid() && halve_.valid() && linear_.valid()) return true;
    halve_ = {};
    error = "The portrait shaders are missing or do not run on this GPU.";
    return false;
}

/// The smaller pictures, each half the one before, laid out in one sheet.
bool PortraitRenderer::shrink(const Sheet& sheet, std::string& error) {
    Scope scope(device_);
    const Level& first = levels_.front();
    auto scratch = scope.texture(int(first.width), int(first.height), PixelFormat::RGBA16Float, "portrait halving");
    if (!scratch.valid()) { error = "No room on the GPU for the photograph."; return false; }
    for (size_t i = 0; i < levels_.size(); ++i) {
        const Level from = i ? levels_[i - 1] : Level{0, 0, uint32_t(width_), uint32_t(height_)}, to = levels_[i];
        const LayerParamsGPU params{{from.x, from.y, from.width, from.height}, {0, 0, to.width, to.height}};
        const bool done = device_.submitAndWait([&](IGpuCommandEncoder& e) {
            const BufferBinding b[] = {BufferBinding::inlineBytes(&params, sizeof params)};
            const TextureBinding t[] = {{i ? sheet.small : sheet.full}, {scratch}};
            e.dispatchCompute(halve_, {b, t, {}}, to.width, to.height);
            e.copyTexture2DRegion(scratch, 0, 0, sheet.small, to.x, to.y, to.width, to.height);
        });
        if (!done) { error = "The GPU could not prepare the photograph."; return false; }
    }
    return true;
}

bool PortraitRenderer::setPhoto(const PortraitPhoto& photo, std::string& error) {
    release();
    if (!pipelines(error)) return false;
    const LayerInput& in = photo.layers;
    if (!in.rgba || !in.inverse_depth || in.width < 16 || in.height < 16 || in.depth_width < 2 || in.depth_height < 2 || !(in.focal_pixels > 0)) {
        error = "The photograph or its depth is missing."; return false;
    }
    const bool same = !photo.rgba || (photo.width == in.width && photo.height == in.height);
    const int w = same ? in.width : photo.width, h = same ? in.height : photo.height;
    if (std::max(w, h) > 16384) { error = "The photograph is larger than the GPU takes."; return false; }

    Layers L = buildLayers(in);
    distances_ = std::move(L.depth);
    double logs = 0; size_t some = 0;
    for (size_t i = 0; i < size_t(in.width) * in.height; i += 97, ++some) logs += std::log(std::max(.3f * in.rgba[i * 4] + .5f * in.rgba[i * 4 + 1] + .2f * in.rgba[i * 4 + 2], 1e-5f));
    typical_ = std::exp(logs / double(some));
    scene_width_ = L.width; scene_height_ = L.height; focal_ = in.focal_pixels;
    const size_t n = size_t(L.width) * L.height;

    // Depths of both layers, and their range around every tile of 4, 8, 16... pixels with its neighbours.
    Large<float> depths(n * 4);
    float top = 1e-3f, low = 1e9f;
    for (size_t i = 0; i < n; ++i) {
        depths[i * 4] = L.front_depth[i]; depths[i * 4 + 1] = L.back_depth[i]; depths[i * 4 + 3] = 1;
        top = std::max(top, L.front_depth[i]); low = std::min({low, L.front_depth[i], L.back_depth[i]});
    }
    nearest_ = top * 1.02; farthest_ = low * .98;
    std::vector<std::array<float, 2>> ranges; range_levels_.clear();
    {
        int tw = (L.width + 3) / 4, th = (L.height + 3) / 4;
        std::vector<std::array<float, 2>> t(size_t(tw) * th, {1e9f, -1e9f});
        for (int y = 0; y < L.height; ++y) for (int x = 0; x < L.width; ++x) {
            auto& r = t[size_t(y / 4) * tw + x / 4]; const size_t i = size_t(y) * L.width + x;
            r[0] = std::min({r[0], L.front_depth[i], L.back_depth[i]}); r[1] = std::max({r[1], L.front_depth[i], L.back_depth[i]});
        }
        while (range_levels_.size() < 14) {
            range_levels_.push_back({uint32_t(ranges.size()), uint32_t(tw), uint32_t(th), 0});
            for (int y = 0; y < th; ++y) for (int x = 0; x < tw; ++x) {
                std::array<float, 2> r{1e9f, -1e9f};
                for (int yy = std::max(0, y - 1); yy <= std::min(th - 1, y + 1); ++yy) for (int xx = std::max(0, x - 1); xx <= std::min(tw - 1, x + 1); ++xx) {
                    const auto& q = t[size_t(yy) * tw + xx]; r[0] = std::min(r[0], q[0]); r[1] = std::max(r[1], q[1]);
                }
                ranges.push_back(r);
            }
            if (std::max(tw, th) <= 2) break;
            const int nw = (tw + 1) / 2, nh = (th + 1) / 2;
            std::vector<std::array<float, 2>> next(size_t(nw) * nh, {1e9f, -1e9f});
            for (int y = 0; y < th; ++y) for (int x = 0; x < tw; ++x) { auto& r = next[size_t(y / 2) * nw + x / 2]; const auto& q = t[size_t(y) * tw + x]; r[0] = std::min(r[0], q[0]); r[1] = std::max(r[1], q[1]); }
            t.swap(next); tw = nw; th = nh;
        }
    }

    // The sheet: the first level across the top, the second under it, the rest stacked beside that.
    width_ = w; height_ = h; levels_.clear();
    uint32_t lw = uint32_t(w), lh = uint32_t(h), sheet_w = 0, sheet_h = 0, x = 0, y = 0;
    while (levels_.size() < 12 && std::max(lw, lh) > 8) {
        lw = (lw + 1) / 2; lh = (lh + 1) / 2;
        if (levels_.size() == 1) y = sheet_h;
        if (levels_.size() == 2) x = levels_[1].width;
        levels_.push_back({x, y, lw, lh});
        if (levels_.size() > 2) y += lh;
        sheet_w = std::max(sheet_w, x + lw); sheet_h = std::max(sheet_h, levels_.back().y + lh);
    }

    Scope keep(device_);
    front_.full = keep.texture(w, h, PixelFormat::RGBA16Float, "portrait front"); front_.small = keep.texture(int(sheet_w), int(sheet_h), PixelFormat::RGBA16Float, "portrait front, smaller");
    back_.full = keep.texture(w, h, PixelFormat::RGBA16Float, "portrait back"); back_.small = keep.texture(int(sheet_w), int(sheet_h), PixelFormat::RGBA16Float, "portrait back, smaller");
    depths_ = keep.texture(L.width, L.height, PixelFormat::RGBA32Float, "portrait depths"); ranges_ = keep.filled(ranges, "portrait depth ranges");
    bool made = keep.textures.size() == 5 && ranges_.valid();
    if (!made) error = "No room on the GPU for the photograph.";
    if (made) {
        Scope scope(device_);
        // The photograph goes up a band at a time, the last one reaching back to be as tall as the rest.
        const int band = std::min(h, 512);
        auto picture = scope.texture(w, band, PixelFormat::RGBA32Float, "portrait photograph");
        auto f = scope.texture(L.width, L.height, PixelFormat::RGBA16Float, "portrait layer"), b = scope.texture(L.width, L.height, PixelFormat::RGBA16Float, "portrait layer");
        const bool carry = !same && L.outlines;
        auto line = scope.texture(carry ? L.width : 1, carry ? L.height : 1, PixelFormat::RGBA16Float, "portrait coverage line"), mixed = scope.texture(carry ? L.width : 1, carry ? L.height : 1, PixelFormat::RGBA16Float, "portrait mixed");
        // Each of these is let go as soon as the GPU has it.
        auto up = [&](GpuTextureHandle to, Large<float>& v) { const auto h16 = halves(v); Large<float>().swap(v); return device_.uploadTexture2D(to, bytes(h16)); };
        made = picture.valid() && f.valid() && b.valid() && line.valid() && mixed.valid() && device_.uploadTexture2D(depths_, bytes(depths));
        Large<float>().swap(depths);
        made = made && up(f, L.front) && up(b, L.back);
        if (made && carry) {
            Large<float> m(n * 4); for (size_t i = 0; i < n; ++i) m[i * 4] = L.mixed[i];
            made = up(line, L.line) && up(mixed, m);
        }
        const float* rgba = same ? in.rgba : photo.rgba;
        for (int done = 0; made && done < h; done += band) {
            const int from = std::min(done, h - band);
            const LayerParamsGPU params{{same ? 1u : 0u, uint32_t(from), uint32_t(L.width), uint32_t(L.height)}, {0, uint32_t(band), uint32_t(w), uint32_t(h)}};
            made = device_.uploadTexture2D(picture, {reinterpret_cast<const uint8_t*>(rgba + size_t(from) * w * 4), size_t(w) * band * 16}) && device_.submitAndWait([&](IGpuCommandEncoder& e) {
                const BufferBinding bb[] = {BufferBinding::inlineBytes(&params, sizeof params)};
                const TextureBinding t[] = {{picture}, {f}, {b}, {line}, {mixed}, {front_.full}, {back_.full}};
                const SamplerBinding s[] = {{linear_}};
                e.dispatchCompute(compose_, {bb, t, s}, uint32_t(w), uint32_t(band));
            });
        }
        device_.trimScratch();
        if (!made) error = "The GPU could not take the photograph.";
    }
    made = made && shrink(front_, error) && shrink(back_, error);
    if (made) { keep.textures.clear(); keep.buffers.clear(); return true; }
    front_ = back_ = {}; depths_ = {}; ranges_ = {}; width_ = height_ = 0;
    return false;
}

bool PortraitRenderer::render(const TakingLens& lens, const PortraitSettings& settings, float* out,
                              const std::function<bool(double)>& progress, PortraitResult& result, std::string& error) {
    if (!hasPhoto()) { error = "No photograph has been set."; return false; }
    const auto started = std::chrono::steady_clock::now();
    const int w = settings.width > 0 ? settings.width : width_, h = settings.height > 0 ? settings.height : height_;
    const bool part = settings.part_width > 0;
    const int left = part ? settings.part_x : 0, above = part ? settings.part_y : 0, pw = part ? settings.part_width : w, ph = part ? settings.part_height : h;
    if (left < 0 || above < 0 || ph <= 0 || left + pw > w || above + ph > h) { error = "That part is outside the picture."; return false; }
    const double N = std::max(settings.f_number > 0 ? settings.f_number : lens.maxAperture(), lens.maxAperture());
    const double metres = std::clamp(settings.focus_metres, .05, 1e5), gap = lens.focus(metres, N);
    const Opening open = lens.opening(N);
    const int rays = std::clamp(settings.rays, 13, 16384);
    result.gap = gap;

    // The photograph keeps its framing. Where the lens sees less than it, the lens's whole field is
    // stretched to the photograph's corners: every blur disc keeps its size on things, and the corners
    // get what the lens does in its corners.
    const std::vector<double> chief = lens.chiefTangents(gap, 64);
    const double covered = std::min(1., lens.halfDiagonal() / lens.reach()) * 63; const int c0 = int(covered);
    const double widest = chief[size_t(c0)] + (chief[size_t(std::min(c0 + 1, 63))] - chief[size_t(c0)]) * (covered - c0);
    const double corner = std::hypot(scene_width_, scene_height_) / 2 / focal_, scale = std::min(1., widest / corner);
    result.coverage = scale;
    std::vector<float> heights(kTangents);
    for (int i = 0, j = 0; i < kTangents; ++i) {
        const double t = corner * scale * i / (kTangents - 1);
        while (j < 62 && chief[size_t(j) + 1] < t) ++j;
        const double a = chief[size_t(j)], b = chief[size_t(j) + 1];
        heights[size_t(i)] = float(lens.reach() / 63 * (j + std::clamp((t - a) / std::max(b - a, 1e-12), 0., 1.)));
    }

    const auto surfaces = lens.gpuSurfaces(); const auto indices = lens.gpuIndices(); const auto boxes = lens.pupilBoxes(gap, open.radius);
    const auto pairs = lens.ghostPairs(); const size_t n = surfaces.size();
    std::vector<float> ratios;
    for (int k = 0; k < kWavelengths; ++k) for (size_t i = 0; i < n; ++i) ratios.push_back(indices[size_t(k) * (n + 1) + i] / indices[size_t(k) * (n + 1) + i + 1]);
    std::vector<std::array<float, 4>> response;
    for (const auto& r : TakingLens::response()) response.push_back({float(r[0] * kWavelengths), float(r[1] * kWavelengths), float(r[2] * kWavelengths), 0});

    Scope scope(device_);
    const auto bs = scope.filled(surfaces, "lens surfaces"), br = scope.filled(ratios, "lens ratios"), bi = scope.filled(indices, "lens indices"), bc = scope.filled(response, "lens response"),
               bp = scope.filled(std::vector<PupilBox>(boxes.begin(), boxes.end()), "lens pupil"), bh = scope.filled(heights, "lens heights"), bg = scope.filled(pairs, "lens pairs");

    PortraitParamsGPU p{};
    auto set4 = [](auto& to, auto a, auto b, auto c, auto d) { using T = std::remove_reference_t<decltype(to[0])>; to[0] = T(a); to[1] = T(b); to[2] = T(c); to[3] = T(d); };
    set4(p.place, scene_width_ / 2., scene_height_ / 2., focal_, 0);
    set4(p.lens, gap, lens.entrancePupil(), scale, std::max(corner * scale, 1e-9));
    set4(p.opening, open.radius, open.blades, .35, open.saw);
    // How far apart a pixel's rays land per unit of defocus, in the picture's pixels.
    set4(p.depth, nearest_, farthest_, 1 / metres, focal_ * width_ / scene_width_ * lens.focalLength() / (2000 * N) * std::sqrt(3.14159265 / rays));
    set4(p.scene, scene_width_, scene_height_, open.rounding, lens.reach());
    set4(p.noise, kNoise / std::sqrt(double(rays)), typical_ * .1, 3 * kPass, 0);
    set4(p.tables, levels_.size(), range_levels_.size(), kTangents, pairs.size());
    for (size_t i = 0; i < levels_.size(); ++i) set4(p.levels[i], levels_[i].x, levels_[i].y, levels_[i].width, levels_[i].height);
    for (size_t i = 0; i < range_levels_.size(); ++i) std::memcpy(p.ranges[i], range_levels_[i].data(), 16);
    auto sized = [&](int sw, int sh, int y0, int batch, int before) {
        PortraitParamsGPU q = p;
        set4(q.size, sw, sh, y0, rays); set4(q.rays, batch, before, n, 0);
        q.place[3] = float(double(scene_width_) / sw);
        return q;
    };
    auto fail = [&](const char* why) { error = why; return false; };
    if (!(bs.valid() && br.valid() && bi.valid() && bc.valid() && bp.valid() && bh.valid() && bg.valid())) return fail("No room on the GPU for the lens.");

    // What a white scene would be at every tangent. A pixel's rays are weighed against what they would have
    // brought of it, which takes off the noise of how many of them the lens let through.
    std::array<std::array<float, 3>, kWhite> white{};
    {
        const auto even = scope.buffer(uint64_t(kWhite) * kWhiteRows * 32, "lens white");
        std::vector<float> got(size_t(kWhite) * kWhiteRows * 8);
        const bool ok = even.valid() && device_.submitAndWait([&](IGpuCommandEncoder& e) {
            e.clearBuffer(even, 0, uint64_t(kWhite) * kWhiteRows * 32);
            auto q = sized(kWhite, kWhiteRows, 0, kWhiteRays, 0);
            q.rays[3] = 1; q.flare[3] = 0; q.place[3] = float(corner * focal_ / (kWhite - 1));
            const BufferBinding b[] = {BufferBinding::inlineBytes(&q, sizeof q), {bs}, {br}, {bc}, {bp}, {bh}, {ranges_}, {even}};
            const TextureBinding t[] = {{front_.full}, {front_.small}, {back_.full}, {back_.small}, {depths_}}; const SamplerBinding s[] = {{linear_}};
            e.dispatchCompute(rays_, {b, t, s}, uint32_t(kWhite), uint32_t(kWhiteRows), 1, 16, 16, 1);
        });
        if (!ok || !device_.readbackBuffer(even, {reinterpret_cast<uint8_t*>(got.data()), got.size() * 4}, 0)) return fail("The GPU could not render the picture.");
        for (size_t i = 0; i < kWhite; ++i) for (size_t c = 0; c < 3; ++c) {
            double sum = 0; for (size_t y = 0; y < size_t(kWhiteRows); ++y) sum += got[(y * kWhite + i) * 8 + 4 + c];
            white[i][c] = float(sum / (double(kWhiteRays) * kWhiteRows));
        }
    }
    const float axis = 1 / std::max(white[0][1], 1e-12f);  // a white scene is 1 in the middle of the picture
    for (auto& at : white) for (float& v : at) v *= axis;
    // Flare is soft, so a small picture of it is enough.
    const double reflect = settings.flare < 0 ? lens.reflectance() : settings.flare;
    int fw = 0, fh = 0; std::vector<float> flare;
    if (reflect > 0 && !pairs.empty() && levels_.size() > 2) {
        const double k = std::min(1., double(kFlareEdge) / std::max(w, h));
        fw = std::max(8, int(std::lround(w * k))); fh = std::max(8, int(std::lround(h * k)));
        const auto survey = scope.buffer(uint64_t(kHeights) * pairs.size() * 16, "lens flare boxes"), sums = scope.buffer(uint64_t(fw) * (fh + 8) * 16, "lens flare");
        if (!survey.valid() || !sums.valid()) return fail("No room on the GPU for the flare.");
        set4(p.flare, lens.rearClear(), reflect * reflect, corner * scale, 0);
        bool ok = device_.submitAndWait([&](IGpuCommandEncoder& e) {
            e.clearBuffer(sums, 0, uint64_t(fw) * (fh + 8) * 16);
            const auto q = sized(fw, fh, 0, 0, 0);
            const BufferBinding b[] = {BufferBinding::inlineBytes(&q, sizeof q), {bs}, {bi}, {bg}, {survey}};
            e.dispatchCompute(survey_, {b, {}, {}}, uint32_t(pairs.size()), kHeights, 1, 8, 4, 1);
        });
        for (int before = 0; ok && before < kFlareRays; before += 13) {
            if (progress && !progress(.02)) { result.cancelled = true; return true; }
            ok = device_.submitAndWait([&](IGpuCommandEncoder& e) {
                const auto q = sized(fw, fh, 0, 13, before);
                const BufferBinding b[] = {BufferBinding::inlineBytes(&q, sizeof q), {bs}, {bi}, {bg}, {survey}, {bc}, {bh}, {sums}};
                const TextureBinding t[] = {{front_.small}}; const SamplerBinding s[] = {{linear_}};
                e.dispatchCompute(flare_, {b, t, s}, uint32_t(fw), uint32_t(fh), 1, 8, 8, 1);
            });
        }
        flare.resize(size_t(fw) * fh * 4);
        if (!ok || !device_.readbackBuffer(sums, {reinterpret_cast<uint8_t*>(flare.data()), flare.size() * 4}, 0)) return fail("The GPU could not render the flare.");
        for (size_t i = 0; i < flare.size(); i += 4) for (size_t c = 0; c < 3; ++c) flare[i + c] *= axis / std::max(flare[i + 3], 1.f);
        // A Gaussian of 1.6 pixels takes the rays' noise off.
        float g[6]; float sum = 0; for (int i = 0; i < 6; ++i) { g[i] = std::exp(-.5f * i * i / 2.56f); sum += g[i] * (i ? 2 : 1); }
        std::vector<float> q(flare.size());
        for (int pass = 0; pass < 2; ++pass) {
            const int dx = pass ? 0 : 1, dy = pass;
            for (int y = 0; y < fh; ++y) for (int x = 0; x < fw; ++x) for (int c = 0; c < 3; ++c) {
                float v = 0;
                for (int i = -5; i <= 5; ++i) v += g[std::abs(i)] * flare[(size_t(std::clamp(y + i * dy, 0, fh - 1)) * fw + std::clamp(x + i * dx, 0, fw - 1)) * 4 + c];
                q[(size_t(y) * fw + x) * 4 + c] = v / sum;
            }
            flare.swap(q);
        }
    }

    // Rows of the sums stay the picture's width; a part fills the start of each. Pixels share their looks at the
    // noise by 16 x 16, so a part is widened to whole ones to have the pixels the whole picture has.
    const int left16 = left / 16 * 16, above16 = above / 16 * 16, pw16 = std::min((left + pw + 15) / 16 * 16, w) - left16, ph16 = std::min((above + ph + 15) / 16 * 16, h) - above16;
    p.flare[3] = float(left16);
    const uint64_t tile = uint64_t(w) * kTileRows * 32;
    const auto sums = scope.buffer(tile, "portrait rays");
    if (!sums.valid()) return fail("No room on the GPU for the picture.");
    Large<float> read(size_t(w) * kTileRows * 8);

    double took = 0;
    for (int done_rows = 0; done_rows < ph16; done_rows += kTileRows) {
        const int y0 = above16 + done_rows, th = std::min(kTileRows, ph16 - done_rows);
        for (int before = 0, batch = kPass; before < rays; before += batch) {
            // Rays grow fewer as blocks settle, so a turn takes as many passes as the last one leaves room for.
            if (before) batch = std::clamp(int(batch / kPass * kSubmit / std::max(took, 1e-4)), 1, 2 * batch / kPass) * kPass;
            const auto turn = std::chrono::steady_clock::now();
            const double done = (done_rows + double(th) * before / rays) / ph16;
            if (progress && !progress(.03 + .97 * done)) { result.cancelled = true; return true; }
            const bool ok = device_.submitAndWait([&](IGpuCommandEncoder& e) {
                if (!before) e.clearBuffer(sums, 0, tile);
                for (int k = before; k < std::min(before + batch, rays); k += kPass) {
                    const auto q = sized(w, h, y0, std::min(kPass, rays - k), k);
                    const BufferBinding b[] = {BufferBinding::inlineBytes(&q, sizeof q), {bs}, {br}, {bc}, {bp}, {bh}, {ranges_}, {sums}};
                    const TextureBinding t[] = {{front_.full}, {front_.small}, {back_.full}, {back_.small}, {depths_}}; const SamplerBinding s[] = {{linear_}};
                    e.dispatchCompute(rays_, {b, t, s}, uint32_t(pw16), uint32_t(th), 1, 16, 16, 1);
                }
            });
            if (!ok) return fail("The GPU could not render the picture.");
            took = std::chrono::duration<double>(std::chrono::steady_clock::now() - turn).count();
        }
        if (!device_.readbackBuffer(sums, {reinterpret_cast<uint8_t*>(read.data()), size_t(w) * th * 32}, 0)) return fail("The GPU could not deliver the picture.");
        const int first = std::max(y0, above), last = std::min(y0 + th, above + ph);
        parallelFor(last - first, 16, [&](int a, int b) { for (int row = first + a; row < first + b; ++row) {
            const float* in = &read[(size_t(row - y0) * w + size_t(left - left16)) * 8]; float* to = out + size_t(row - above) * pw * 4;
            const float fy = fh ? std::clamp((row + .5f) * fh / h - .5f, 0.f, float(fh - 1)) : 0; const int ya = int(fy), yb = std::min(ya + 1, std::max(fh - 1, 0));
            for (int x = 0; x < pw; ++x) {
                const float* rayed = in + size_t(x) * 8;
                const double dx = (left + x + .5) * scene_width_ / w - scene_width_ / 2., dy = (row + .5) * scene_width_ / w - scene_height_ / 2.;
                const float at = std::min(float(std::sqrt(dx * dx + dy * dy) / focal_ / corner), .9999f) * (kWhite - 1); const int a0 = int(at);
                for (int c = 0; c < 3; ++c) {
                    const float whole = white[size_t(a0)][size_t(c)] + (white[size_t(a0) + 1][size_t(c)] - white[size_t(a0)][size_t(c)]) * (at - a0);
                    to[x * 4 + c] = rayed[4 + c] > 0 ? rayed[c] / rayed[4 + c] * whole : 0;
                }
                to[x * 4 + 3] = 1;
                if (!fw) continue;
                const float fx = std::clamp((left + x + .5f) * fw / w - .5f, 0.f, float(fw - 1)), tx = fx - int(fx), ty = fy - ya; const int xa = int(fx), xb = std::min(xa + 1, fw - 1);
                for (int c = 0; c < 3; ++c) {
                    auto at = [&](int yy, int xx) { return flare[(size_t(yy) * fw + xx) * 4 + c]; };
                    to[x * 4 + c] += (at(ya, xa) * (1 - tx) + at(ya, xb) * tx) * (1 - ty) + (at(yb, xa) * (1 - tx) + at(yb, xb) * tx) * ty;
                }
            }
        } });
    }
    if (progress) progress(1);
    result.seconds = std::chrono::duration<double>(std::chrono::steady_clock::now() - started).count();
    return true;
}

} // namespace film::portrait
