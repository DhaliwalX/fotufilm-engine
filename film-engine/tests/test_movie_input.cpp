// A movie decoder's frame read on the GPU (MovieInput.slang, MovieDisplay.slang) against a plain CPU
// reading of the same planes: every layout, depth, siting and turn, the resize, and the display table.
//
//   test_movie_input <shader_dir>

#include "test_gpu.hpp"

#include "film/graph/movie_input.hpp"

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <iostream>
#include <random>
#include <string>
#include <vector>

using namespace film::compute;
using namespace film::graph;

namespace {

int g_failures = 0;

float fromHalf(uint16_t h) {
    const float sign = (h & 0x8000u) ? -1.0f : 1.0f;
    const int exponent = (h >> 10) & 31, mantissa = h & 1023;
    if (exponent == 0) return sign * std::ldexp(float(mantissa), -24);
    return sign * std::ldexp(float(1024 + mantissa), exponent - 25);
}

struct Case {
    std::string name;
    uint32_t w, h;
    int bits;            // 8 or 10
    bool high;           // ten bits at the top of sixteen
    bool apart;          // Cb and Cr in planes of their own
    uint32_t sub_x, sub_y;
    bool centred;
    int turns;           // clockwise quarter turns to upright
    uint32_t pad;        // extra samples in a row
};

/// A smooth picture with some texture, so a wrong siting or turn shows.
struct Planes {
    std::vector<uint16_t> y, cb, cr;
    uint32_t cw, ch;
};

Planes paint(const Case& c) {
    Planes p;
    p.cw = (c.w + c.sub_x - 1) / c.sub_x;
    p.ch = (c.h + c.sub_y - 1) / c.sub_y;
    const float unit = float(1 << (c.bits - 8));
    std::mt19937 rng(7);
    for (uint32_t y = 0; y < c.h; ++y)
        for (uint32_t x = 0; x < c.w; ++x)
            p.y.push_back(uint16_t((16 + 200 * (0.5f + 0.4f * std::sin(x * 0.21f) * std::cos(y * 0.13f)) + float(rng() % 8)) * unit));
    for (uint32_t y = 0; y < p.ch; ++y)
        for (uint32_t x = 0; x < p.cw; ++x) {
            p.cb.push_back(uint16_t((128 + 60 * std::sin(x * 0.3f + y * 0.1f)) * unit));
            p.cr.push_back(uint16_t((128 + 60 * std::cos(x * 0.15f - y * 0.27f)) * unit));
        }
    return p;
}

constexpr float kToP3[9] = {0.8225f, 0.1774f, 0.0f, 0.0332f, 0.9669f, 0.0f, 0.0171f, 0.0724f, 0.9108f};
constexpr float kToRec2020[9] = {0.7538f, 0.1986f, 0.0476f, 0.0457f, 0.9418f, 0.0125f, -0.0012f, 0.0176f, 0.9836f};

float transfer(float v) { const float m = std::fabs(v); return std::copysign(std::max(std::pow(m, 1.961f), m / 16.0f), v); }

std::vector<float> transferTable() {
    std::vector<float> t(4096);
    for (size_t i = 0; i < t.size(); ++i) t[i] = transfer(-0.5f + 2.0f * float(i) / 4095.0f);
    return t;
}

void runPlanes(IGpuDevice& dev, MovieStage& stage, const Case& c, uint32_t shrink) {
    const Planes p = paint(c);
    const int shift = c.high ? 16 - c.bits : 0;
    const bool wide = c.bits > 8;
    // Pack as a decoder would, rows padded with a value that would show.
    const auto pack = [&](std::initializer_list<const std::vector<uint16_t>*> sources, uint32_t w, uint32_t h, uint32_t& stride) {
        std::vector<uint8_t> out;
        const uint32_t channels = uint32_t(sources.size());
        stride = (w + c.pad) * channels * (wide ? 2 : 1);
        for (uint32_t y = 0; y < h; ++y)
            for (uint32_t x = 0; x < w + c.pad; ++x)
                for (const auto* s : sources) {
                    const uint16_t v = x < w ? uint16_t((*s)[size_t{y} * w + x] << shift) : uint16_t(0xFFFF);
                    out.push_back(uint8_t(v & 0xFF));
                    if (wide) out.push_back(uint8_t(v >> 8));
                }
        return out;
    };
    MovieFrame f;
    f.width = c.w; f.height = c.h; f.chroma_width = p.cw; f.chroma_height = p.ch;
    f.bytes_per_sample = wide ? 2 : 1;
    f.chroma_centred_x = f.chroma_centred_y = c.centred;
    const auto luma = pack({&p.y}, c.w, c.h, f.strides[0]);
    std::vector<uint8_t> second, third;
    if (c.apart) {
        second = pack({&p.cb}, p.cw, p.ch, f.strides[1]);
        third  = pack({&p.cr}, p.cw, p.ch, f.strides[2]);
        f.planes[2] = third.data();
    } else {
        second = pack({&p.cb, &p.cr}, p.cw, p.ch, f.strides[1]);
    }
    f.planes[0] = luma.data();
    f.planes[1] = second.data();

    const float uvs[4][6] = {{1, 0, 0, 0, 1, 0}, {0, 1, 0, -1, 0, 1}, {-1, 0, 1, 0, -1, 1}, {0, -1, 1, 1, 0, 0}};
    std::copy_n(uvs[c.turns], 3, f.uv_x);
    std::copy_n(uvs[c.turns] + 3, 3, f.uv_y);

    const float unit = float(1 << (c.bits - 8)), top = (wide ? 65535.0f : 255.0f) / float(1 << shift);
    const float ys = top / (219 * unit), cs = top / (224 * unit), y0 = -16.0f / 219.0f, c0 = -128.0f / 224.0f;
    const float rv = 1.5748f, gu = -0.187324f, gv = -0.468124f, bu = 1.8556f;
    const float rows[12] = {ys, 0, rv * cs, y0 + rv * c0, ys, gu * cs, gv * cs, y0 + (gu + gv) * c0, ys, bu * cs, 0, y0 + bu * c0};
    std::copy_n(rows, 12, f.to_signal);
    const auto table = transferTable();
    f.curve = table; f.curve_first = -0.5f; f.curve_last = 1.5f;
    std::copy_n(kToP3, 9, f.to_linear);
    f.clip = true;
    std::copy_n(kToRec2020, 9, f.to_scene);

    const bool side = c.turns % 2 == 1;
    const uint32_t w = (side ? c.h : c.w) / shrink, h = (side ? c.w : c.h) / shrink;
    auto scene = dev.createTexture({w, h, 1, PixelFormat::RGBA16Float, TextureDim::Tex2D,
                                    TextureUsage::Sampled | TextureUsage::Storage | TextureUsage::CopySrc, "Scene"});
    std::string err;
    std::vector<uint16_t> got(size_t{w} * h * 4);
    if (!stage.write(f, scene, err) || !dev.readbackTexture2D(scene, {reinterpret_cast<uint8_t*>(got.data()), got.size() * 2}, w * 8)) {
        std::cerr << "[FAIL] " << c.name << ": " << err << " " << dev.lastError() << "\n";
        ++g_failures;
        dev.destroyTexture(scene);
        return;
    }
    dev.destroyTexture(scene);

    // The CPU's reading: the signal of a stored pixel, chroma bilinear from where its samples sit.
    const auto chroma = [&](const std::vector<uint16_t>& plane, uint32_t x, uint32_t y) {
        const auto at = [&](float v, uint32_t sub, uint32_t n, int& a, int& b, float& t) {
            const float q = sub == 1 ? v : v * 0.5f - (c.centred ? 0.25f : 0.0f);
            const int low = int(std::floor(q));
            t = q - float(low);
            a = std::clamp(low, 0, int(n) - 1);
            b = std::clamp(low + 1, 0, int(n) - 1);
        };
        int x0, x1, r0, r1; float tx, ty;
        at(float(x), c.sub_x, p.cw, x0, x1, tx);
        at(float(y), c.sub_y, p.ch, r0, r1, ty);
        const auto v = [&](int cx, int cy) { return float(plane[size_t(cy) * p.cw + size_t(cx)]); };
        return ((v(x0, r0) * (1 - tx) + v(x1, r0) * tx) * (1 - ty) + (v(x0, r1) * (1 - tx) + v(x1, r1) * tx) * ty - 128 * unit) / (224 * unit);
    };
    double sum = 0, worst = 0;
    for (uint32_t y = 0; y < h; ++y)
        for (uint32_t x = 0; x < w; ++x) {
            float s[3] = {};
            for (uint32_t j = 0; j < shrink; ++j)
                for (uint32_t i = 0; i < shrink; ++i) {
                    const uint32_t ux = x * shrink + i, uy = y * shrink + j;
                    uint32_t sx = ux, sy = uy;
                    if (c.turns == 1) { sx = uy; sy = c.h - 1 - ux; }
                    if (c.turns == 2) { sx = c.w - 1 - ux; sy = c.h - 1 - uy; }
                    if (c.turns == 3) { sx = c.w - 1 - uy; sy = ux; }
                    const float l = (float(p.y[size_t{sy} * c.w + sx]) - 16 * unit) / (219 * unit);
                    const float cb = chroma(p.cb, sx, sy), cr = chroma(p.cr, sx, sy);
                    s[0] += l + rv * cr; s[1] += l + gu * cb + gv * cr; s[2] += l + bu * cb;
                }
            float light[3], p3[3];
            for (int k = 0; k < 3; ++k) light[k] = transfer(s[k] / float(shrink * shrink));
            for (int k = 0; k < 3; ++k)
                p3[k] = std::clamp(kToP3[k * 3] * light[0] + kToP3[k * 3 + 1] * light[1] + kToP3[k * 3 + 2] * light[2], 0.0f, 1.0f);
            for (int k = 0; k < 3; ++k) {
                const float want = kToRec2020[k * 3] * p3[0] + kToRec2020[k * 3 + 1] * p3[1] + kToRec2020[k * 3 + 2] * p3[2];
                const double off = std::fabs(want - fromHalf(got[(size_t{y} * w + x) * 4 + size_t(k)]));
                sum += off;
                worst = std::max(worst, off);
            }
        }
    const double mean = sum / (double(w) * h * 3);
    // A GPU's filter weights have eight bits; a reduction's chroma reads are fewer than its pixels.
    const bool ok = shrink == 1 ? worst < 0.006 && mean < 0.0008 : worst < 0.05 && mean < 0.004;
    std::cout << (ok ? "  ok   " : "[FAIL] ") << c.name << " /" << shrink << ": mean " << mean << ", worst " << worst << "\n";
    if (!ok) ++g_failures;
}

void runCodes(IGpuDevice& dev, MovieStage& stage) {
    const uint32_t w = 64, h = 32;
    std::vector<uint8_t> codes(size_t{w} * h * 4);
    std::mt19937 rng(3);
    for (auto& v : codes) v = uint8_t(rng() & 255u);
    std::vector<float> line(4096);
    for (size_t i = 0; i < line.size(); ++i) { const float v = float(i) / 4095.0f; line[i] = v * v; }
    MovieFrame f;
    f.planes[0] = codes.data(); f.strides[0] = w * 4; f.width = w; f.height = h;
    f.curve = line;
    const auto usage = TextureUsage::Sampled | TextureUsage::Storage | TextureUsage::CopySrc;
    auto scene  = dev.createTexture({w, h, 1, PixelFormat::RGBA16Float, TextureDim::Tex2D, usage, "Scene"});
    auto target = dev.createTexture({w, h, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D, usage, "Codes"});
    // Back through its inverse, a different gain a channel in the table: each code comes back scaled.
    const float gains[3] = {1.0f, 0.5f, 0.25f};
    std::vector<float> back(4096 * 3);
    for (size_t i = 0; i < 4096; ++i) for (size_t c = 0; c < 3; ++c) back[i * 3 + c] = float(i) / 4095.0f * gains[c];
    const float identity[9] = {1, 0, 0, 0, 1, 0, 0, 0, 1};
    std::string err;
    std::vector<uint8_t> got(codes.size());
    const bool ran = stage.write(f, scene, err) && stage.display(scene, identity, back, 1.0f, target, err) &&
                     dev.readbackTexture2D(target, got, w * 4);
    int worst = 0;
    for (size_t i = 0; ran && i < codes.size(); ++i)
        if (i % 4 != 3) worst = std::max(worst, std::abs(int(got[i]) - int(std::lround(float(codes[i]) * gains[i % 4]))));
    const bool ok = ran && worst <= 1;
    std::cout << (ok ? "  ok   " : "[FAIL] ") << "packed codes and the display table: worst " << worst << " codes " << err << "\n";
    if (!ok) ++g_failures;

    // And into half floats, past display white.
    auto light = dev.createTexture({w, h, 1, PixelFormat::RGBA16Float, TextureDim::Tex2D, usage, "Light"});
    for (auto& v : back) v *= 6.0f;
    std::vector<uint16_t> halves(codes.size());
    const bool shown = stage.display(scene, identity, back, 1.0f, light, err) &&
                       dev.readbackTexture2D(light, {reinterpret_cast<uint8_t*>(halves.data()), halves.size() * 2u}, w * 8);
    float off = 0.0f;
    for (size_t i = 0; shown && i < codes.size(); ++i)
        if (i % 4 != 3) off = std::max(off, std::fabs(fromHalf(halves[i]) - float(codes[i]) / 255.0f * gains[i % 4] * 6.0f));
    const bool bright = shown && off < 0.012f;
    std::cout << (bright ? "  ok   " : "[FAIL] ") << "the display table past white: worst " << off << " " << err << "\n";
    if (!bright) ++g_failures;
    dev.destroyTexture(light);

    MovieFrame bad = f;
    bad.strides[0] = w;
    if (stage.write(bad, scene, err)) { std::cerr << "[FAIL] a frame with short rows was taken\n"; ++g_failures; }
    if (stage.write(f, target, err)) { std::cerr << "[FAIL] an 8-bit scene was taken\n"; ++g_failures; }
    dev.destroyTexture(scene);
    dev.destroyTexture(target);
}

} // namespace

int main(int argc, char** argv) {
    if (argc < 2) { std::cerr << "usage: test_movie_input <shader_dir>\n"; return 2; }
    auto dev = createTestDevice(argv[1]);
    if (!dev) { std::cerr << "no GPU for " << argv[1] << "\n"; return 1; }
    {
        MovieStage stage(*dev);
        const std::vector<Case> cases = {
            {"8-bit 4:2:0 interleaved",      96, 64, 8, false, false, 2, 2, false, 0, 0},
            {"8-bit 4:2:0 apart, padded",    96, 64, 8, false, true,  2, 2, false, 0, 32},
            {"8-bit 4:2:0 centred",          96, 64, 8, false, false, 2, 2, true,  0, 16},
            {"8-bit 4:2:0 odd size",         95, 63, 8, false, true,  2, 2, false, 0, 1},
            {"8-bit 4:2:2",                  96, 64, 8, false, true,  2, 1, false, 0, 0},
            {"8-bit 4:4:4",                  96, 64, 8, false, true,  1, 1, false, 0, 0},
            {"10-bit low 4:2:0",             96, 64, 10, false, true, 2, 2, false, 0, 0},
            {"10-bit high 4:2:0",            96, 64, 10, true, false, 2, 2, false, 0, 0},
            {"a quarter turn",               96, 64, 8, false, false, 2, 2, false, 1, 0},
            {"half a turn",                  96, 64, 8, false, false, 2, 2, false, 2, 0},
            {"three quarter turns",          96, 64, 8, false, false, 2, 2, false, 3, 0},
        };
        for (const auto& c : cases) runPlanes(*dev, stage, c, 1);
        for (const size_t i : {size_t{0}, size_t{8}}) for (const uint32_t s : {2u, 4u}) runPlanes(*dev, stage, cases[i], s);
        runCodes(*dev, stage);
    }
    std::cout << (g_failures ? "movie input: FAILED\n" : "movie input: passed\n");
    return g_failures ? 1 : 0;
}
