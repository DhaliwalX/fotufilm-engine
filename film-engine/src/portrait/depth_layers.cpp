#include "film/portrait/depth_layers.hpp"

#include "plane.hpp"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstring>
#include <limits>

namespace film::portrait {
namespace {

using Mask = Large<uint8_t>;

/// Gives back what is done with, as a picture's worth of each adds up on a phone.
template <typename... V> void letGo(V&... v) { (V().swap(v), ...); }

/// Smallest or largest value within `r` along a line (van Herk).
template <typename Pick> void extremeLine(const float* in, float* out, int n, int r, int step, Pick pick, std::vector<float>& tmp) {
    const int k = 2 * r + 1, padded = ((n + 2 * r + k - 1) / k) * k;
    tmp.resize(size_t(padded) * 3);
    float *v = tmp.data(), *f = v + padded, *g = f + padded;
    for (int i = 0; i < padded; ++i) v[i] = in[size_t(std::clamp(i - r, 0, n - 1)) * step];
    for (int i = 0; i < padded; ++i) f[i] = i % k ? pick(f[i - 1], v[i]) : v[i];
    for (int i = padded; i-- > 0;) g[i] = (i + 1) % k && i + 1 < padded ? pick(g[i + 1], v[i]) : v[i];
    for (int i = 0; i < n; ++i) out[size_t(i) * step] = pick(g[i], f[i + k - 1]);
}
template <typename Pick> Plane extreme(const Plane& in, Size s, int r, Pick pick) {
    Plane mid(in.size()), out(in.size());
    parallelFor(s.h, kGrain, [&](int a, int b) { std::vector<float> t; for (int y = a; y < b; ++y)
        extremeLine(&in[size_t(y) * s.w], &mid[size_t(y) * s.w], s.w, r, 1, pick, t); });
    parallelFor(s.w, kGrain, [&](int a, int b) { std::vector<float> t; for (int x = a; x < b; ++x)
        extremeLine(&mid[x], &out[x], s.h, r, s.w, pick, t); });
    return out;
}
Plane lowest(const Plane& p, Size s, int r) { return extreme(p, s, r, [](float a, float b) { return std::min(a, b); }); }
Plane highest(const Plane& p, Size s, int r) { return extreme(p, s, r, [](float a, float b) { return std::max(a, b); }); }

/// The nearest marked pixel to every pixel and how far it is (Felzenszwalb and Huttenlocher); -1 when none is marked.
struct Nearest { Large<int32_t> index; Plane distance; };
template <typename Marked> Nearest nearest(Size s, Marked marked) {
    Nearest out; out.index.assign(s.count(), -1); out.distance.assign(s.count(), 1e9f);
    Large<int32_t> row(s.count(), -1);  // the nearest marked row in this column
    parallelFor(s.w, 64, [&](int a, int b) {
        for (int x = a; x < b; ++x) {
            int last = -1;
            for (int y = 0; y < s.h; ++y) { const size_t i = size_t(y) * s.w + x; if (marked(i)) last = y; row[i] = last; }
            last = -1;
            for (int y = s.h; y-- > 0;) {
                const size_t i = size_t(y) * s.w + x;
                if (marked(i)) last = y;
                if (last >= 0 && (row[i] < 0 || last - y < y - row[i])) row[i] = last;
            }
        }
    });
    parallelFor(s.h, kGrain, [&](int a, int b) {
        std::vector<int> v(size_t(s.w)); std::vector<double> z(size_t(s.w) + 1);
        for (int y = a; y < b; ++y) {
            const int32_t* r = &row[size_t(y) * s.w];
            auto g = [&](int x) { const double d = y - r[x]; return d * d; };
            int k = -1;
            for (int x = 0; x < s.w; ++x) {
                if (r[x] < 0) continue;
                double at = -1e18;
                while (k >= 0) {
                    at = ((g(x) + double(x) * x) - (g(v[k]) + double(v[k]) * v[k])) / (2. * x - 2. * v[k]);
                    if (at > z[k]) break;
                    --k;
                }
                if (k < 0) at = -1e18;
                v[++k] = x; z[k] = at; z[k + 1] = 1e18;
            }
            if (k < 0) continue;
            for (int x = 0, j = 0; x < s.w; ++x) {
                while (z[j + 1] < x) ++j;
                const int c = v[j]; const size_t i = size_t(y) * s.w + x;
                out.index[i] = int32_t(size_t(r[c]) * s.w + c);
                out.distance[i] = float(std::sqrt(double(x - c) * (x - c) + g(c)));
            }
        }
    });
    return out;
}

/// Pulls the soft ramps a network leaves at outlines to the nearer of the two sides.
void snapEdges(Plane& inv, Size s, int r) {
    const Plane lo = lowest(inv, s, r), hi = highest(inv, s, r);
    each(s, [&](size_t i) { if (hi[i] - lo[i] > .10f * hi[i] + .01f) inv[i] = inv[i] - lo[i] > hi[i] - inv[i] ? hi[i] : lo[i]; });
}

/// The stops that put the picture's log average at a middle grey, held back at the highlights.
float autoExposure(const float* rgba, Size s) {
    const size_t step = std::max<size_t>(1, s.count() / 400000);
    std::vector<float> y; double sum = 0;
    for (size_t i = 0; i < s.count(); i += step) {
        const float v = std::max(.2627f * rgba[i * 4] + .6780f * rgba[i * 4 + 1] + .0593f * rgba[i * 4 + 2], 1e-4f);
        y.push_back(v); sum += std::log(v);
    }
    const double mean = std::exp(sum / double(y.size()));
    auto top = y.begin() + std::ptrdiff_t(double(y.size() - 1) * .97);
    std::nth_element(y.begin(), top, y.end());
    return std::exp2(float(std::clamp(std::min(std::log2(.13 / mean), std::log2(1.6 / *top)), -3., 5.)));
}

/// Coverage inside the band, from the photograph's own colours.
struct Matting {
    Size s; const Large<float>& rgb;  // about 0..1, 3 channels
    Plane alpha; Large<int32_t> unknown, place; Large<std::array<float, 25>> rowsOf;

    void laplacian(const Mask& unk) {
        place.assign(s.count(), -1);
        for (size_t i = 0; i < s.count(); ++i) if (unk[i]) { place[i] = int32_t(unknown.size()); unknown.push_back(int32_t(i)); }
        rowsOf.assign(unknown.size(), {});
        // A window writes to its own three rows, so every third row of windows is independent.
        for (int phase = 0; phase < 3; ++phase) parallelFor((s.h - 2 + 2 - phase) / 3, 8, [&](int a, int b) {
            for (int q = a; q < b; ++q) { const int y = 1 + phase + q * 3; if (y < s.h - 1) for (int x = 1; x < s.w - 1; ++x) window(x, y); }
        });
    }

    void window(int x, int y) {
        int32_t at[9]; bool any = false;
        for (int k = 0; k < 9; ++k) { at[k] = place[size_t(y + k / 3 - 1) * s.w + (x + k % 3 - 1)]; any |= at[k] >= 0; }
        if (!any) return;
        double c[9][3], mean[3] = {0, 0, 0};
        for (int k = 0; k < 9; ++k) { const float* p = &rgb[(size_t(y + k / 3 - 1) * s.w + (x + k % 3 - 1)) * 3]; for (int d = 0; d < 3; ++d) mean[d] += c[k][d] = p[d]; }
        double a00 = kEps, a01 = 0, a02 = 0, a11 = kEps, a12 = 0, a22 = kEps;
        for (auto& v : c) {
            for (int d = 0; d < 3; ++d) v[d] -= mean[d] / 9;
            a00 += v[0] * v[0]; a01 += v[0] * v[1]; a02 += v[0] * v[2]; a11 += v[1] * v[1]; a12 += v[1] * v[2]; a22 += v[2] * v[2];
        }
        const double k0 = a11 * a22 - a12 * a12, k1 = a02 * a12 - a01 * a22, k2 = a01 * a12 - a02 * a11, det = a00 * k0 + a01 * k1 + a02 * k2;
        // The covariance is the sum over nine, so its inverse is nine times the sum's.
        const double g = 9 / det, m00 = k0 * g, m01 = k1 * g, m02 = k2 * g, m11 = (a00 * a22 - a02 * a02) * g, m12 = (a01 * a02 - a00 * a12) * g, m22 = (a00 * a11 - a01 * a01) * g;
        for (int i = 0; i < 9; ++i) {
            if (at[i] < 0) continue;
            const double u = m00 * c[i][0] + m01 * c[i][1] + m02 * c[i][2], v = m01 * c[i][0] + m11 * c[i][1] + m12 * c[i][2], w = m02 * c[i][0] + m12 * c[i][1] + m22 * c[i][2];
            auto& row = rowsOf[size_t(at[i])];
            for (int j = 0; j < 9; ++j)
                row[size_t((j / 3 - i / 3 + 2) * 5 + (j % 3 - i % 3 + 2))] += float((i == j ? 1. : 0.) - (1 + u * c[j][0] + v * c[j][1] + w * c[j][2]) / 9);
        }
    }

    /// One row of the matrix against a whole picture.
    float apply(size_t u, const Plane& p) const {
        const int i = unknown[u], x = i % s.w, y = i / s.w; const auto& row = rowsOf[u]; float sum = 0;
        if (x >= 2 && y >= 2 && x < s.w - 2 && y < s.h - 2) {
            for (int dy = 0; dy < 5; ++dy) { const float *q = &p[size_t(i + (dy - 2) * s.w - 2)], *r = &row[size_t(dy) * 5]; sum += r[0] * q[0] + r[1] * q[1] + r[2] * q[2] + r[3] * q[3] + r[4] * q[4]; }
            return sum;
        }
        for (int k = 0; k < 25; ++k) { const int xx = x + k % 5 - 2, yy = y + k / 5 - 2; if (xx >= 0 && yy >= 0 && xx < s.w && yy < s.h) sum += row[size_t(k)] * p[size_t(yy) * s.w + xx]; }
        return sum;
    }

    /// Conjugate gradients for (matrix + pull) alpha = pull * guess, the sure pixels held.
    void solve(const Mask& unk, const Plane& guess, const Plane& pull) {
        laplacian(unk);
        const int n = int(unknown.size()), part = 8192;
        if (!n) return;
        Plane known = alpha, p(s.count(), 0.f), r(size_t(n), 0), q(size_t(n), 0), inverse(size_t(n), 0), x(size_t(n), 0);
        for (int32_t i : unknown) { known[size_t(i)] = 0; p[size_t(i)] = guess[size_t(i)]; }
        std::vector<double> partial(size_t(n / part + 1) * 2);
        auto total = [&](int which) { double t = 0; for (size_t i = size_t(which); i < partial.size(); i += 2) t += partial[i]; return t; };
        auto over = [&](auto f) { std::fill(partial.begin(), partial.end(), 0.); parallelFor(n, part, [&](int a, int b) { f(a, b, &partial[size_t(a / part) * 2]); }); };
        over([&](int a, int b, double* t) { for (int u = a; u < b; ++u) {
            const size_t i = size_t(unknown[size_t(u)]); const float c = pull[i], rhs = c * guess[i] - apply(size_t(u), known);
            x[u] = guess[i]; inverse[u] = 1 / (c + rowsOf[size_t(u)][12]); r[u] = rhs - (c * guess[i] + apply(size_t(u), p));
            t[0] += double(r[u]) * inverse[u] * r[u]; t[1] += double(rhs) * rhs;
        } });
        double rz = total(0); const double bb = total(1);
        parallelFor(n, part, [&](int a, int b) { for (int u = a; u < b; ++u) p[size_t(unknown[size_t(u)])] = inverse[u] * r[u]; });
        for (int it = 0; it < 2000 && rz > 0; ++it) {
            over([&](int a, int b, double* t) { for (int u = a; u < b; ++u) { const size_t i = size_t(unknown[size_t(u)]); q[u] = pull[i] * p[i] + apply(size_t(u), p); t[0] += double(q[u]) * p[i]; } });
            const double pq = total(0); if (!(pq > 0)) break;
            const float step = float(rz / pq);
            over([&](int a, int b, double* t) { for (int u = a; u < b; ++u) {
                x[u] += step * p[size_t(unknown[size_t(u)])]; r[u] -= step * q[u]; t[0] += double(r[u]) * r[u] * inverse[u]; t[1] += double(r[u]) * r[u];
            } });
            const double next = total(0); if (total(1) < 1e-10 * bb) break;
            const float keep = float(next / rz); rz = next;
            parallelFor(n, part, [&](int a, int b) { for (int u = a; u < b; ++u) { float& v = p[size_t(unknown[size_t(u)])]; v = inverse[u] * r[u] + keep * v; } });
        }
        for (int u = 0; u < n; ++u) alpha[size_t(unknown[size_t(u)])] = std::clamp(x[u], 0.f, 1.f);
    }

    static constexpr double kEps = 1e-5;
};

/// The colour of the near side and of the far side in mixed pixels: each pixel is their blend, and both
/// run smoothly where coverage does. Solved from a single colour down to the full size.
void split(const float* rgba, const Plane& alpha, Size s, Large<float>& F, Large<float>& B) {
    std::array<double, 3> f{}, b{}; double nf = 1e-5, nb = 1e-5;
    for (size_t i = 0; i < s.count(); i += 7) {
        if (alpha[i] > .9f) { for (int c = 0; c < 3; ++c) f[size_t(c)] += rgba[i * 4 + size_t(c)]; ++nf; }
        if (alpha[i] < .1f) { for (int c = 0; c < 3; ++c) b[size_t(c)] += rgba[i * 4 + size_t(c)]; ++nb; }
    }
    Size was{1, 1};
    F.assign(3, 0); B.assign(3, 0);
    for (size_t c = 0; c < 3; ++c) { F[c] = float(f[c] / nf); B[c] = float(b[c] / nb); }
    const int levels = std::max(1, int(std::ceil(std::log2(std::max(s.w, s.h)))));
    for (int level = 0; level <= levels; ++level) {
        const Size n{std::max(1, int(std::lround(std::pow(s.w, double(level) / levels)))), std::max(1, int(std::lround(std::pow(s.h, double(level) / levels))))};
        Large<float> I(n.count() * 3), nextF(n.count() * 3), nextB(n.count() * 3); Plane a(n.count());
        rows(n, [&](int y) { for (int x = 0; x < n.w; ++x) {
            const size_t i = size_t(y) * n.w + x, from = size_t(int64_t(y) * s.h / n.h) * s.w + size_t(int64_t(x) * s.w / n.w), prior = size_t(int64_t(y) * was.h / n.h) * was.w + size_t(int64_t(x) * was.w / n.w);
            a[i] = alpha[from];
            for (size_t c = 0; c < 3; ++c) { I[i * 3 + c] = std::max(rgba[from * 4 + c], 0.f); nextF[i * 3 + c] = F[prior * 3 + c]; nextB[i * 3 + c] = B[prior * 3 + c]; }
        } });
        F.swap(nextF); B.swap(nextB); was = n;
        for (int it = 0, most = n.w <= 32 && n.h <= 32 ? 10 : 2; it < most; ++it) for (int colour = 0; colour < 2; ++colour) rows(n, [&](int y) {
            for (int x = (y + colour) & 1; x < n.w; x += 2) {
                const size_t i = size_t(y) * n.w + x; const float a0 = a[i], a1 = 1 - a0;
                float m00 = a0 * a0, m11 = a1 * a1, rf[3], rb[3];
                for (size_t c = 0; c < 3; ++c) { rf[c] = a0 * I[i * 3 + c]; rb[c] = a1 * I[i * 3 + c]; }
                const size_t side[4] = {x ? i - 1 : i, x + 1 < n.w ? i + 1 : i, y ? i - size_t(n.w) : i, y + 1 < n.h ? i + size_t(n.w) : i};
                for (size_t j : side) { const float d = 1e-5f + std::abs(a0 - a[j]); m00 += d; m11 += d; for (size_t c = 0; c < 3; ++c) { rf[c] += d * F[j * 3 + c]; rb[c] += d * B[j * 3 + c]; } }
                const float m01 = a0 * a1, k = 1 / (m00 * m11 - m01 * m01);
                for (size_t c = 0; c < 3; ++c) { F[i * 3 + c] = std::max(0.f, k * (m11 * rf[c] - m01 * rb[c])); B[i * 3 + c] = std::max(0.f, k * (m00 * rb[c] - m01 * rf[c])); }
            }
        });
    }
}

/// Coverage as a straight line of the colour around every pixel of the band, averaged over the lines
/// through it: what the matting equations assume, kept so a larger copy can be read with it.
Large<float> coverageLine(const Large<float>& rgb, const Plane& alpha, const Mask& mixed, Size s) {
    Large<float> own(s.count() * 4, 0.f);
    each(s, [&](size_t i) { own[i * 4 + 3] = alpha[i]; });
    rows(s, [&](int y) {
        if (y < 2 || y >= s.h - 2) return;
        for (int x = 2; x < s.w - 2; ++x) {
            const size_t i = size_t(y) * s.w + x; if (!mixed[i]) continue;
            double m[3] = {}, ma = 0, v[6] = {}, c[3] = {};
            for (int dy = -2; dy <= 2; ++dy) for (int dx = -2; dx <= 2; ++dx) {
                const size_t j = i + size_t(dy * s.w + dx); const float* p = &rgb[j * 3]; const double a = alpha[j];
                for (int d = 0; d < 3; ++d) { m[d] += p[d]; c[d] += p[d] * a; } ma += a;
                v[0] += p[0] * p[0]; v[1] += p[0] * p[1]; v[2] += p[0] * p[2]; v[3] += p[1] * p[1]; v[4] += p[1] * p[2]; v[5] += p[2] * p[2];
            }
            for (double& q : m) q /= 25;
            ma /= 25;
            const double e = 1e-4, a00 = v[0] / 25 - m[0] * m[0] + e, a01 = v[1] / 25 - m[0] * m[1], a02 = v[2] / 25 - m[0] * m[2], a11 = v[3] / 25 - m[1] * m[1] + e, a12 = v[4] / 25 - m[1] * m[2], a22 = v[5] / 25 - m[2] * m[2] + e;
            for (int d = 0; d < 3; ++d) c[d] = c[d] / 25 - m[d] * ma;
            const double k0 = a11 * a22 - a12 * a12, k1 = a02 * a12 - a01 * a22, k2 = a01 * a12 - a02 * a11, det = a00 * k0 + a01 * k1 + a02 * k2;
            const double l0 = (k0 * c[0] + k1 * c[1] + k2 * c[2]) / det, l1 = (k1 * c[0] + (a00 * a22 - a02 * a02) * c[1] + (a01 * a02 - a00 * a12) * c[2]) / det, l2 = (k2 * c[0] + (a01 * a02 - a00 * a12) * c[1] + (a00 * a11 - a01 * a01) * c[2]) / det;
            own[i * 4] = float(l0); own[i * 4 + 1] = float(l1); own[i * 4 + 2] = float(l2); own[i * 4 + 3] = float(ma - l0 * m[0] - l1 * m[1] - l2 * m[2]);
        }
    });
    return own;
}

} // namespace

Layers buildLayers(const LayerInput& in) {
    const Size s{in.width, in.height}; const size_t n = s.count();
    Layers out; out.width = s.w; out.height = s.h;
    {
        Plane small(in.inverse_depth, in.inverse_depth + size_t(in.depth_width) * in.depth_height);
        for (float& v : small) v = std::isfinite(v) ? std::max(v, 0.f) : 0;
        snapEdges(small, {in.depth_width, in.depth_height}, 2);
        out.depth = resized(small.data(), in.depth_width, in.depth_height, s);
        snapEdges(out.depth, s, 3);
    }
    const Plane& inv = out.depth;
    out.front.assign(in.rgba, in.rgba + n * 4);
    each(s, [&](size_t i) { for (size_t c = 0; c < 3; ++c) { float& v = out.front[i * 4 + c]; v = std::isfinite(v) ? std::max(v, 0.f) : 0; } out.front[i * 4 + 3] = 1; });
    out.front_depth = inv; out.back_depth = inv; out.back = out.front;
    each(s, [&](size_t i) { out.back[i * 4 + 3] = 0; });

    // An outline: the blur differs by more than three pixels across it.
    const double px = in.focal_pixels * in.pupil_radius;
    const int k = std::max(2, int(std::lround(std::max(s.w, s.h) / 1100.)));
    const Plane lo = lowest(inv, s, k), hi = highest(inv, s, k);
    auto jump = [&](size_t i) { const float d = hi[i] - lo[i]; return d * px > 3 && d > .08f * hi[i]; };
    Nearest line = nearest(s, jump);
    if (line.index[0] < 0) return out;
    out.outlines = true;
    const Plane& di = line.distance;
    Mask isn(n);
    each(s, [&](size_t i) { const size_t j = size_t(line.index[i]); isn[i] = inv[i] > (hi[j] + lo[j]) / 2; });
    // How far off the depth map draws an outline. Wider, and busy backgrounds pass for the near side.
    const double usual = std::max(4., std::max(s.w, s.h) / 240.);
    const int r = std::max(1, int(std::lround(usual * (1 + std::clamp(in.edge_refinement, -1., 1.)))));

    // Pixels safely on one side: farther than r from the outline, or the middle of anything thinner.
    auto core = [&](bool side) {
        Plane own(n); each(s, [&](size_t i) { own[i] = bool(isn[i]) == side ? di[i] : 0; });
        const Plane ridge = highest(own, s, r); Mask m(n);
        each(s, [&](size_t i) { m[i] = bool(isn[i]) == side && (di[i] > float(r) || (di[i] >= .65f * ridge[i] && di[i] > 1.5f)); });
        return m;
    };
    const Mask near = core(true), far = core(false);
    Mask unk(n); each(s, [&](size_t i) { unk[i] = !near[i] && !far[i] && di[i] <= float(r); });
    const Nearest toNear = nearest(s, [&](size_t i) { return near[i] != 0; }), toFar = nearest(s, [&](size_t i) { return far[i] != 0; });
    const bool sides = toNear.index[0] >= 0 && toFar.index[0] >= 0;

    const float gain = autoExposure(out.front.data(), s);
    Large<float> rgb(n * 3);
    each(s, [&](size_t i) { for (size_t c = 0; c < 3; ++c) rgb[i * 3 + c] = std::min(out.front[i * 4 + c] * gain, 1.5f); });

    // First guess: where a pixel's colour lies between the typical near and far colours around it, and
    // the step of the depth map where those look alike.
    Plane guess(n), pull(n, .01f);
    {
        Large<float> a(n * 4), b(n * 4);
        each(s, [&](size_t i) { for (size_t c = 0; c < 3; ++c) { const float v = std::sqrt(rgb[i * 3 + c]); a[i * 4 + c] = near[i] ? v : 0; b[i * 4 + c] = far[i] ? v : 0; } a[i * 4 + 3] = near[i]; b[i * 4 + 3] = far[i]; });
        blur(a, s, 4, .8 * r); blur(b, s, 4, .8 * r);
        each(s, [&](size_t i) {
            if (!unk[i]) return;
            const float wn = a[i * 4 + 3], wf = b[i * 4 + 3]; float q = 0, d = 0;
            for (size_t c = 0; c < 3; ++c) { const float F = a[i * 4 + c] / std::max(wn, 1e-5f), B = b[i * 4 + c] / std::max(wf, 1e-5f), v = F - B; q += v * v; d += (std::sqrt(rgb[i * 3 + c]) - B) * v; }
            float t = std::clamp(d / std::max(q, 1e-5f), 0.f, 1.f); t = std::clamp((t - .12f) / .76f, 0.f, 1.f);
            const float step = std::clamp(.5f + (isn[i] ? di[i] : -di[i]) / (.5f * r), 0.f, 1.f);
            const float sure = wn > 1e-3f && wf > 1e-3f ? std::clamp((std::sqrt(q) - .08f) / .15f, 0.f, 1.f) : 0;
            guess[i] = sure * t + (1 - sure) * step;
            if (in.matte && sides) {
                const float mn = in.matte[toNear.index[i]], mf = in.matte[toFar.index[i]];
                if (std::abs(mn - mf) > .6f) { guess[i] = std::clamp((in.matte[i] - mf) / (mn - mf), 0.f, 1.f); pull[i] = .03f; }
            }
        });
    }
    Matting matting{s, rgb, Plane(n), {}, {}, {}};
    each(s, [&](size_t i) { matting.alpha[i] = isn[i]; });
    matting.solve(unk, guess, pull);
    letGo(matting.unknown, matting.place, matting.rowsOf, guess, pull, unk);
    Plane& alpha = matting.alpha;
    each(s, [&](size_t i) { alpha[i] = std::clamp((alpha[i] - .2f) / .6f, 0.f, 1.f); });
    Large<float> F, B;
    split(out.front.data(), alpha, s, F, B);

    // Just inside an outline the depth map already slides towards the background, and hair and other loose
    // edges drawn at those distances blur. They take the distance from deeper in the near side instead.
    Plane steady = inv;
    if (sides) {
        const float deep = float(std::max(r, int(std::lround(std::max(s.w, s.h) / 40.))));
        Plane own(n); each(s, [&](size_t i) { own[i] = isn[i] ? di[i] : 0; });
        const Plane ridge = highest(own, s, int(deep));
        const Nearest in = nearest(s, [&](size_t i) { return isn[i] && (di[i] > deep || (di[i] >= .65f * ridge[i] && di[i] > 1.5f)); });
        if (in.index[0] >= 0) each(s, [&](size_t i) {
            const float inner = inv[size_t(in.index[i])];
            if (!isn[i]) { if (di[i] <= float(r)) steady[i] = inner; }
            else if (di[i] < deep) steady[i] = inner + (inv[i] - inner) * di[i] / deep;
        });
    }

    Mask mixed(n); out.mixed.assign(n, 0.f);
    each(s, [&](size_t i) {
        if (near[i]) out.front_depth[i] = steady[i];
        if (!(di[i] <= float(r)) || near[i] || far[i]) return;
        const bool see = alpha[i] > 0;
        out.front_depth[i] = see ? steady[i] : (sides ? inv[toFar.index[i]] : inv[i]);
        if (see && alpha[i] < 1) { mixed[i] = 1; out.mixed[i] = 1; for (size_t c = 0; c < 3; ++c) out.front[i * 4 + c] = F[i * 3 + c]; }
        if (see) out.front[i * 4 + 3] = alpha[i];
    });
    letGo(F, steady);
    out.line = coverageLine(rgb, alpha, mixed, s);
    each(s, [&](size_t i) { for (size_t c = 0; c < 3; ++c) out.line[i * 4 + c] *= gain; });
    letGo(rgb);

    // The back layer: everything near within reach of the largest blur disc is removed. Mixed pixels that
    // are mostly background keep their own background colour; only what the subject hides is painted in.
    std::vector<float> spread; for (size_t i = 0, step = std::max<size_t>(1, n / 500000); i < n; i += step) spread.push_back(hi[i] - lo[i]);
    auto top = spread.begin() + std::ptrdiff_t(double(spread.size() - 1) * .999);
    std::nth_element(spread.begin(), top, spread.end());
    const float reach = float(std::min(double(*top) * px * 1.1 + 4 * k, std::max(s.w, s.h) * .12)), clearOf = std::max(4 * reach, s.w * .1f);
    Plane hole(n); Mask own(n);
    each(s, [&](size_t i) {
        const bool band = di[i] <= float(r) && !near[i] && !far[i]; own[i] = band && alpha[i] < .6f;
        hole[i] = ((di[i] < reach && isn[i] && !own[i]) || (band && !own[i])) ? 1.f : 0.f;
    });
    hole = highest(hole, s, 1);
    Large<float> back(n * 4);
    each(s, [&](size_t i) {
        if (own[i] && alpha[i] < .3f) hole[i] = 0;
        for (size_t c = 0; c < 3; ++c) back[i * 4 + c] = std::sqrt(own[i] ? B[i * 3 + c] : out.front[i * 4 + c]);
        // A front pixel takes the near side's colour above; behind it the photograph's own is meant.
        if (!own[i] && mixed[i]) for (size_t c = 0; c < 3; ++c) back[i * 4 + c] = std::sqrt(std::max(0.f, in.rgba[i * 4 + c]));
        back[i * 4 + 3] = own[i] && sides ? inv[toFar.index[i]] : inv[i];
    });
    letGo(B);
    auto source = [&](size_t i) { return hole[i] == 0 && (own[i] || !(isn[i] && di[i] < clearOf)); };
    Nearest from = nearest(s, source);
    if (from.index[0] < 0) from = nearest(s, [&](size_t i) { return hole[i] == 0; });
    if (from.index[0] < 0) return out;
    Large<float> carried(n * 4);
    each(s, [&](size_t i) { std::memcpy(&carried[i * 4], &back[size_t(from.index[i]) * 4], 16); });
    Large<float> filled = carried;
    for (int radius : {3, 8, 20, 45}) {  // softer the farther in, so only carried colour spreads
        Large<float> g = carried; blur(g, s, 4, radius * .6);
        each(s, [&](size_t i) { const float t = std::clamp((from.distance[i] - radius * .6f) / radius, 0.f, 1.f); if (t > 0) for (size_t c = 0; c < 4; ++c) filled[i * 4 + c] += (g[i * 4 + c] - filled[i * 4 + c]) * t; });
    }
    each(s, [&](size_t i) {
        const float* v = hole[i] > 0 ? &filled[i * 4] : &back[i * 4];
        for (size_t c = 0; c < 3; ++c) out.back[i * 4 + c] = v[c] * v[c];
        out.back[i * 4 + 3] = hole[i] > 0 || own[i] ? 1.f : 0.f;
        out.back_depth[i] = hole[i] > 0 ? std::min(filled[i * 4 + 3], back[i * 4 + 3]) : back[i * 4 + 3];
    });
    return out;
}

} // namespace film::portrait
