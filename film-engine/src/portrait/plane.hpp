#pragma once
// Pictures of floats and the few things done to all of them.

#include "film/portrait/pages.hpp"
#include "parallel.hpp"

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <vector>

namespace film::portrait {

using Plane = Large<float>;
inline constexpr int kGrain = 16;

struct Size { int w, h; size_t count() const { return size_t(w) * size_t(h); } };

template <typename F> void rows(Size s, F&& f) {
    parallelFor(s.h, kGrain, [&](int a, int b) { for (int y = a; y < b; ++y) f(y); });
}
template <typename F> void each(Size s, F&& f) {
    rows(s, [&](int y) { for (size_t i = size_t(y) * s.w, e = i + s.w; i < e; ++i) f(i); });
}

/// A Gaussian blur of interleaved channels as three running means, the edge held.
inline void blur(Plane& p, Size s, int channels, double sigma) {
    int radius[3];
    const double ideal = std::sqrt(12 * sigma * sigma / 3 + 1);
    int lo = int(ideal); if (lo % 2 == 0) --lo;
    const int m = int(std::lround((12 * sigma * sigma - 3. * lo * lo - 12. * lo - 9) / (-4. * lo - 4)));
    for (int i = 0; i < 3; ++i) radius[i] = ((i < m ? lo : lo + 2) - 1) / 2;
    Plane q(p.size());
    const int c = channels;
    for (int pass = 0; pass < 3; ++pass) {
        const int r = radius[pass];
        if (r < 1) continue;
        const float k = 1.f / float(2 * r + 1);
        rows(s, [&](int y) {
            const float* in = &p[size_t(y) * s.w * c]; float* out = &q[size_t(y) * s.w * c];
            for (int ch = 0; ch < c; ++ch) {
                double sum = 0;
                for (int i = -r; i <= r; ++i) sum += in[std::clamp(i, 0, s.w - 1) * c + ch];
                for (int x = 0; x < s.w; ++x) {
                    out[x * c + ch] = float(sum) * k;
                    sum += in[std::min(x + r + 1, s.w - 1) * c + ch] - in[std::max(x - r, 0) * c + ch];
                }
            }
        });
        const int across = s.w * c, part = 256;
        parallelFor(across, part, [&](int a, int b) {
            std::vector<double> sum(size_t(b - a), 0);
            auto at = [&](int y) { return &q[size_t(std::clamp(y, 0, s.h - 1)) * across + a]; };
            for (int i = -r; i <= r; ++i) { const float* in = at(i); for (int x = 0; x < b - a; ++x) sum[x] += in[x]; }
            for (int y = 0; y < s.h; ++y) {
                float* out = &p[size_t(y) * across + a]; const float *in = at(y + r + 1), *gone = at(y - r);
                for (int x = 0; x < b - a; ++x) { out[x] = float(sum[x]) * k; sum[x] += in[x] - gone[x]; }
            }
        });
    }
}

/// A picture at another size, straight lines between its pixels.
inline Plane resized(const float* in, int iw, int ih, Size s) {
    Plane out(s.count());
    rows(s, [&](int y) {
        const float fy = std::clamp((y + .5f) * ih / s.h - .5f, 0.f, float(ih - 1)); const int y0 = int(fy), y1 = std::min(y0 + 1, ih - 1); const float ty = fy - y0;
        for (int x = 0; x < s.w; ++x) {
            const float fx = std::clamp((x + .5f) * iw / s.w - .5f, 0.f, float(iw - 1)); const int x0 = int(fx), x1 = std::min(x0 + 1, iw - 1); const float tx = fx - x0;
            const float a = in[size_t(y0) * iw + x0], b = in[size_t(y0) * iw + x1], c = in[size_t(y1) * iw + x0], d = in[size_t(y1) * iw + x1];
            out[size_t(y) * s.w + x] = (a + (b - a) * tx) * (1 - ty) + (c + (d - c) * tx) * ty;
        }
    });
    return out;
}

} // namespace film::portrait
