#include "film/portrait/depth_picture.hpp"

#include "plane.hpp"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>

namespace film::portrait {
namespace {

constexpr double kPi = 3.14159265358979323846;
constexpr double kCropPart = .6;  // of the picture's width and height, so neighbours overlap by a fifth

struct Weights { int first = 0; std::vector<float> w; };

/// Lanczos over three lobes of the coarser of the two grids, reading `part` of the line from `start` on.
std::vector<Weights> lanczos(int from, int to, double start = 0, double part = 1) {
    const double scale = from * part / to, wide = std::max(scale, 1.), reach = 3 * wide;
    std::vector<Weights> all(static_cast<size_t>(to));
    for (int i = 0; i < to; ++i) {
        const double c = start * from + (i + .5) * scale; Weights& k = all[size_t(i)];
        k.first = std::max(0, int(std::floor(c - reach + .5)));
        const int last = std::min(from, int(std::floor(c + reach + .5)));
        double sum = 0;
        for (int j = k.first; j < last; ++j) {
            const double x = (j + .5 - c) / wide * kPi, v = std::fabs(x) < 1e-9 ? 1 : std::sin(x) / x * std::sin(x / 3) / (x / 3);
            k.w.push_back(float(v)); sum += v;
        }
        for (float& v : k.w) v = float(v / sum);
    }
    return all;
}

/// Where a turned picture's pixel lies in the picture as stored.
inline size_t stored(int x, int y, int w, int h, int turns) {  // w, h: of the stored picture
    switch (turns & 3) {
    case 1: return size_t(x) * w + size_t(w - 1 - y);
    case 2: return size_t(h - 1 - y) * w + size_t(w - 1 - x);
    case 3: return size_t(h - 1 - x) * w + size_t(y);
    default: return size_t(y) * w + x;
    }
}

} // namespace

std::vector<float> depthInput(const float* rgba, int width, int height, int turns, int out_width, int out_height, int crop) {
    // Exposure: the log average at .13, held back so the brightest few percent stay within the shoulder.
    std::vector<float> light; double logs = 0;
    const int step = std::max(1, std::max(width, height) / 800);
    for (int y = step / 2; y < height; y += step) for (int x = step / 2; x < width; x += step) {
        const float* p = rgba + (size_t(y) * width + x) * 4;
        const float l = std::max(.2627f * p[0] + .6780f * p[1] + .0593f * p[2], 1e-4f);
        light.push_back(l); logs += std::log2(l);
    }
    auto high = light.begin() + std::ptrdiff_t(light.size() * 97 / 100); std::nth_element(light.begin(), high, light.end());
    const double ev = std::clamp(std::min(std::log2(.13) - logs / double(light.size()), std::log2(1.6 / *high)), -3., 5.);
    const float gain = float(std::exp2(ev));
    auto tone = [&](float v) {
        v = std::max(v * gain, 0.f);
        if (v > .6f) v = .6f + .4f * (1 - std::exp(-(v - .6f) / .4f));
        return v <= .0031308f ? 12.92f * v : 1.055f * std::pow(v, 1 / 2.4f) - .055f;
    };

    const bool turned = turns & 1; const int w = turned ? out_height : out_width, h = turned ? out_width : out_height;
    // Which end of the stored picture's lines the crop is at, with the picture stood upright.
    const int right = crop & 1, low = crop >> 1 & 1, ends[4][2] = {{right, low}, {1 - low, right}, {1 - right, 1 - low}, {low, 1 - right}};
    const double part = crop < 0 ? 1 : kCropPart, at_x = crop < 0 ? 0 : ends[turns & 3][0] * (1 - part), at_y = crop < 0 ? 0 : ends[turns & 3][1] * (1 - part);
    const auto across = lanczos(width, w, at_x, part), down = lanczos(height, h, at_y, part);
    Large<float> narrow(size_t(height) * w * 3), small(size_t(h) * w * 3);
    parallelFor(height, 16, [&](int a, int b) {
        std::vector<float> row(size_t(width) * 3);
        for (int y = a; y < b; ++y) {
            for (int x = 0; x < width; ++x) {
                const float* p = rgba + (size_t(y) * width + x) * 4;
                row[size_t(x) * 3] = tone(1.6605f * p[0] - .5876f * p[1] - .0728f * p[2]);
                row[size_t(x) * 3 + 1] = tone(-.1246f * p[0] + 1.1329f * p[1] - .0083f * p[2]);
                row[size_t(x) * 3 + 2] = tone(-.0182f * p[0] - .1006f * p[1] + 1.1187f * p[2]);
            }
            for (int x = 0; x < w; ++x) for (int c = 0; c < 3; ++c) {
                const Weights& k = across[size_t(x)]; float v = 0;
                for (size_t i = 0; i < k.w.size(); ++i) v += k.w[i] * row[(size_t(k.first) + i) * 3 + c];
                narrow[(size_t(y) * w + x) * 3 + c] = v;
            }
        }
    });
    parallelFor(h, 8, [&](int a, int b) { for (int y = a; y < b; ++y) {
        const Weights& k = down[size_t(y)];
        for (int x = 0; x < w * 3; ++x) {
            float v = 0; for (size_t i = 0; i < k.w.size(); ++i) v += k.w[i] * narrow[(size_t(k.first) + i) * w * 3 + x];
            small[size_t(y) * w * 3 + x] = std::clamp(v, 0.f, 1.f);
        }
    } });
    std::vector<float> out(size_t(out_width) * out_height * 3);
    for (int y = 0; y < out_height; ++y) for (int x = 0; x < out_width; ++x) for (int c = 0; c < 3; ++c)
        out[size_t(c) * out_width * out_height + size_t(y) * out_width + x] = small[stored(x, y, w, h, turns) * 3 + c];
    return out;
}

Large<float> mergeDepth(const float* whole, const float* crops, int width, int height) {
    const Size s{width * 2, height * 2}, c{int(std::lround(s.w * kCropPart)), int(std::lround(s.h * kCropPart))};
    const auto logs = [&](const float* z) {
        Plane p(size_t(width) * height);
        for (size_t i = 0; i < p.size(); ++i) p[i] = std::log(std::isfinite(z[i]) ? std::clamp(z[i], 1e-3f, 1000.f) : 1000.f);
        return p;
    };
    const auto fade = [](int n) { Plane f(static_cast<size_t>(n)); for (int i = 0; i < n; ++i) f[size_t(i)] = float(.5 - .5 * std::cos(2 * kPi * (i + 1) / (n + 1))); return f; };
    const Plane base = resized(logs(whole).data(), width, height, s), fx = fade(c.w), fy = fade(c.h);
    Plane sum(s.count(), 0.f), weight(s.count(), 0.f);
    for (int k = 0; k < kDepthCrops; ++k) {
        const int x0 = k & 1 ? s.w - c.w : 0, y0 = k >> 1 ? s.h - c.h : 0;
        Plane near = resized(logs(crops + size_t(k) * width * height).data(), width, height, c), off(c.count());
        rows(c, [&](int y) { for (int x = 0; x < c.w; ++x) off[size_t(y) * c.w + x] = base[size_t(y + y0) * s.w + x + x0] - near[size_t(y) * c.w + x]; });
        // The whole picture's distances, with the crop's fine changes.
        blur(off, c, 1, std::max(s.w, s.h) * 24 / 1024.);
        rows(c, [&](int y) { for (int x = 0; x < c.w; ++x) {
            const size_t i = size_t(y) * c.w + x, o = size_t(y + y0) * s.w + x + x0; const float w = fx[size_t(x)] * fy[size_t(y)] + 1e-3f;
            sum[o] += w * (near[i] + off[i]); weight[o] += w;
        } });
    }
    each(s, [&](size_t i) { sum[i] = std::exp(sum[i] / weight[i]); });
    return sum;
}

std::vector<float> inverseDepth(const float* canonical, int width, int height, int turns, double focal_over_width) {
    const bool turned = turns & 1; const int w = turned ? height : width, h = turned ? width : height;
    const double focal = turned ? focal_over_width * w / h : focal_over_width;  // over the upright picture's width
    std::vector<float> out(size_t(w) * h);
    for (int y = 0; y < height; ++y) for (int x = 0; x < width; ++x) {
        const float z = canonical[size_t(y) * width + x];
        // Models answer a thousand widths and more for the sky.
        out[stored(x, y, w, h, turns)] = std::isfinite(z) && z < 900 ? float(1 / (focal * std::max(z, 1e-4f))) : 0.f;
    }
    return out;
}

namespace {

/// A row of sRGB colours from far to near, as linear Rec. 2020 in between.
struct Ramp {
    std::array<std::array<float, 3>, 256> at;
    explicit Ramp(const std::vector<uint32_t>& stops) {
        for (size_t i = 0; i < at.size(); ++i) {
            const float p = float(i) / 255 * float(stops.size() - 1); const size_t k = std::min(size_t(p), stops.size() - 2);
            float v[3];
            for (int c = 0; c < 3; ++c) {
                const auto part = [&](size_t s) { return float(stops[s] >> (16 - 8 * c) & 255) / 255; };
                const float e = part(k) + (part(k + 1) - part(k)) * (p - float(k));
                v[c] = e <= .04045f ? e / 12.92f : std::pow((e + .055f) / 1.055f, 2.4f);
            }
            at[i] = {.6274f * v[0] + .3293f * v[1] + .0433f * v[2], .0691f * v[0] + .9195f * v[1] + .0114f * v[2], .0164f * v[0] + .0880f * v[1] + .8956f * v[2]};
        }
    }
    const std::array<float, 3>& operator()(float v) const { return at[size_t(std::clamp(v, 0.f, 1.f) * 255 + .5f)]; }
};

} // namespace

void depthPicture(const Large<float>& inverse, int width, int height, double focal_over_width,
                  double focus_metres, double pupil, DepthColors colors, float* rgba) {
    std::vector<float> some; for (size_t i = 0; i < inverse.size(); i += 37) some.push_back(std::max(inverse[i], 1e-3f));
    auto at = [&](double q) { auto p = some.begin() + std::ptrdiff_t(q * double(some.size() - 1)); std::nth_element(some.begin(), p, some.end()); return std::log(*p); };
    const float low = float(at(.02)), high = float(at(.995)), span = std::max(high - low, .1f);
    const float focus = float(1 / std::max(focus_metres, .01)), blur = float(focal_over_width * pupil * 1500);
    static const Ramp rainbow({0x26105c, 0x2b4fd8, 0x1fa9e0, 0x25c98a, 0xa8d93a, 0xf7c52b, 0xf2702a, 0xb3141f});
    static const Ramp heat({0x05030f, 0x2a0b4f, 0x6d1a66, 0xb4324f, 0xe65a2b, 0xf99a1c, 0xfbe58a});
    static const Ramp ocean({0x2c0a45, 0x3c3a80, 0x2f6a8c, 0x22958a, 0x4cbf6d, 0xa9d93c, 0xf7e74a});
    static const Ramp sides({0x1a3fc4, 0x4c7be8, 0xa9c3f5, 0xf4f1ea, 0xf7c795, 0xee8630, 0xc64a08});
    const Ramp* ramp = colors == DepthColors::rainbow ? &rainbow : colors == DepthColors::heat ? &heat : colors == DepthColors::ocean ? &ocean : nullptr;
    parallelFor(height, 32, [&](int a, int b) { for (size_t i = size_t(a) * width; i < size_t(b) * width; ++i) {
        const float d = inverse[i], v = std::clamp((std::log(std::max(d, 1e-3f)) - low) / span, 0.f, 1.f), disc = (d - focus) * blur;
        const float sharp = std::clamp(1.5f - std::fabs(disc) * .5f, 0.f, 1.f);
        float* to = rgba + i * 4;
        to[3] = 1;
        if (colors == DepthColors::focus) {
            // The shape of things still shows, as a little shade.
            const auto& c = sides(.5f + .5f * disc / (std::fabs(disc) + 12)); const float shade = .45f + .55f * v;
            for (int k = 0; k < 3; ++k) to[k] = c[size_t(k)] * shade;
        } else if (ramp) {
            const auto& c = (*ramp)(v);
            for (int k = 0; k < 3; ++k) to[k] = c[size_t(k)] + (.85f - c[size_t(k)]) * sharp * .6f;
        } else {
            // A warm colour at the same lightness.
            const float grey = std::pow(.08f + .84f * v, 2.2f), tint[3] = {1.7f, .9f, .35f}, warm = sharp * .8f;
            for (int k = 0; k < 3; ++k) to[k] = std::min(grey * (1 + warm * (tint[k] - 1)) + warm * .06f * tint[k], 1.f);
        }
    } });
}

double distanceAt(const Large<float>& inverse, int width, int height, double u, double v) {
    const int q = std::max(3, width / 200), cx = std::clamp(int(u * width), 0, width - 1), cy = std::clamp(int(v * height), 0, height - 1);
    std::vector<float> near;
    for (int y = std::max(0, cy - q); y <= std::min(height - 1, cy + q); ++y) for (int x = std::max(0, cx - q); x <= std::min(width - 1, cx + q); ++x) near.push_back(inverse[size_t(y) * width + x]);
    auto middle = near.begin() + std::ptrdiff_t(near.size() / 2); std::nth_element(near.begin(), middle, near.end());
    return 1 / std::max(double(*middle), 1e-4);
}

} // namespace film::portrait
