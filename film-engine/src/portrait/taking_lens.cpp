#include "film/portrait/taking_lens.hpp"

#include "film/assets/json_value.hpp"

#include "parallel.hpp"

#include <algorithm>
#include <cmath>
#include <math.h>

namespace film::portrait {
namespace {

using assets::JsonValue;
constexpr double kD = .587562, kPi = 3.14159265358979323846;

double besselJ0(double x) {
#if defined(_WIN32)
    return ::_j0(x);
#else
    return ::j0(x);
#endif
}

double number(const JsonValue& object, std::string_view key, double fallback) {
    const JsonValue* v = object.find(key);
    return v && v->isNumber() ? v->number() : fallback;
}

/// Solves a 3x3 system by Cramer's rule.
bool solve3(const double m[3][3], const double b[3], std::array<double, 3>& x) {
    auto det = [](const double a[3][3]) {
        return a[0][0] * (a[1][1] * a[2][2] - a[1][2] * a[2][1]) - a[0][1] * (a[1][0] * a[2][2] - a[1][2] * a[2][0])
             + a[0][2] * (a[1][0] * a[2][1] - a[1][1] * a[2][0]);
    };
    const double whole = det(m);
    if (!std::isfinite(whole) || whole == 0) return false;
    for (int c = 0; c < 3; ++c) {
        double part[3][3];
        for (int i = 0; i < 3; ++i) for (int j = 0; j < 3; ++j) part[i][j] = j == c ? b[i] : m[i][j];
        x[c] = det(part) / whole;
    }
    return true;
}

/// n = A + B/l^2 + C/l^4, from three measured indices, or from nd, Vd and the normal-glass line.
bool dispersion(const JsonValue* glass, std::array<double, 3>& out) {
    out = {1, 0, 0};
    if (!glass || glass->isNull()) return true;
    const double lF = .486133, lC = .656273, lg = .435834;
    auto p = [](double l, int e) { return std::pow(l, -e); };
    if (const JsonValue* n = glass->find("n")) {
        if (!n->isArray() || n->array().size() != 3) return false;
        double m[3][3], b[3];
        for (int i = 0; i < 3; ++i) {
            const auto& pair = n->array()[i];
            if (!pair.isArray() || pair.array().size() != 2) return false;
            const double l = pair.array()[0].number();
            if (!(l > .2)) return false;
            m[i][0] = 1; m[i][1] = p(l, 2); m[i][2] = p(l, 4); b[i] = pair.array()[1].number();
        }
        return solve3(m, b, out);
    }
    const double nd = number(*glass, "nd", 0), vd = number(*glass, "vd", 0);
    if (!(nd > 1 && vd > 1)) return false;
    const double dn = (nd - 1) / vd;
    const double m[3][3] = {{1, p(kD, 2), p(kD, 4)}, {0, p(lF, 2) - p(lC, 2), p(lF, 4) - p(lC, 4)},
                            {0, p(lg, 2) - p(lF, 2), p(lg, 4) - p(lF, 4)}};
    const double b[3] = {nd, dn, (.6438 - .001682 * vd) * dn};
    return solve3(m, b, out);
}

} // namespace

const std::array<std::array<double, 3>, kWavelengths>& TakingLens::response() noexcept {
    static const auto table = [] {
        std::array<std::array<double, 3>, kWavelengths> t{};
        const double centre[3] = {.605, .540, .460}, width[3] = {.032, .034, .026};
        for (int c = 0; c < 3; ++c) {
            double sum = 0;
            for (int i = 0; i < kWavelengths; ++i) {
                const double d = (wavelength(i) - centre[c]) / width[c];
                sum += t[i][c] = std::exp(-.5 * d * d);
            }
            for (int i = 0; i < kWavelengths; ++i) t[i][c] /= sum;
        }
        return t;
    }();
    return table;
}

double TakingLens::index(size_t i, double lam) const noexcept {
    const auto& c = surfaces_[i].cauchy;
    const double l2 = lam * lam;
    return c[0] + c[1] / l2 + c[2] / (l2 * l2);
}

bool TakingLens::paraxial(bool reversed, double& focal, double& back) const {
    const size_t n = surfaces_.size();
    double y = 1, u = 0, before = 1;
    for (size_t i = 0; i < n; ++i) {
        const size_t s = reversed ? n - 1 - i : i;
        const double r = reversed ? -surfaces_[s].r : surfaces_[s].r;
        const double after = reversed ? (s ? index(s - 1, kD) : 1) : index(s, kD);
        u -= y * (after - before) / r;
        before = after;
        if (i + 1 < n) y += u / before * (reversed ? surfaces_[s - 1].t : surfaces_[s].t);
    }
    focal = -1 / u; back = -y / u;
    return std::isfinite(focal) && std::isfinite(back);
}

bool TakingLens::trace(Ray& ray, double lam, bool reverse, double stop_radius, double* stop_x, double* stop_y,
                       double* heights, bool clip) const {
    const int n = int(surfaces_.size());
    auto& [x, y, z, u, v, w] = ray;
    for (int k = 0; k < n; ++k) {
        const int i = reverse ? n - 1 - k : k;
        if (size_t(i) == (reverse ? stop_after_ : stop_after_ + 1)) {
            const double t = (stop_z_ - z) / w, sx = x + t * u, sy = y + t * v;
            if (stop_x) *stop_x = sx;
            if (stop_y) *stop_y = sy;
            if (stop_radius >= 0 && sx * sx + sy * sy > stop_radius * stop_radius) return false;
        }
        const Surface& s = surfaces_[i];
        double a = index(i, lam), b = i ? index(i - 1, lam) : 1;
        if (!reverse) std::swap(a, b);
        double zc = z - s.z - s.r;
        const double B = x * u + y * v + zc * w, q = B * B - (x * x + y * y + zc * zc) + s.r * s.r;
        if (!(q > 0)) return false;
        const double root = std::sqrt(q), zv = z - s.z, t0 = -B - root, t1 = -B + root;
        const double t = std::abs(zv + t0 * w) < std::abs(zv + t1 * w) ? t0 : t1;
        x += t * u; y += t * v; z += t * w; zc += t * w;
        const double h2 = x * x + y * y;
        if (heights) heights[i] = std::sqrt(h2);
        if (clip && h2 > s.clear * s.clear) return false;
        double cosine = (x * u + y * v + zc * w) / s.r;
        const double g = -(cosine < 0 ? -1. : 1.) / s.r, e = a / b;
        cosine = std::abs(cosine);
        const double in = 1 - e * e * (1 - cosine * cosine);
        if (!(in > 0)) return false;
        const double m = (e * cosine - std::sqrt(in)) * g;
        u = e * u + m * x; v = e * v + m * y; w = e * w + m * zc;
    }
    return true;
}

bool TakingLens::parse(std::string_view text, TakingLens& out, std::string& error) {
    JsonValue j;
    if (!JsonValue::parse(text, j, error)) return false;
    auto fail = [&](const char* why) { error = why; return false; };
    const JsonValue *name = j.find("name"), *surfaces = j.find("surfaces"), *stop = j.find("stop");
    if (!name || !name->isString() || !surfaces || !surfaces->isArray() || !stop || !stop->isObject())
        return fail("A lens needs a name, surfaces and a stop.");
    const size_t n = surfaces->array().size();
    if (n < 2 || n > size_t(kMaxSurfaces)) return fail("A lens has 2 to 32 surfaces.");
    const double k = number(j, "scale", 1);
    TakingLens L;
    L.name_ = name->string();
    L.fno_ = number(j, "max_aperture", 0);
    L.reflectance_ = number(j, "surface_reflectance", .015);
    if (const JsonValue* f = j.find("frame"); f && f->isArray() && f->array().size() == 2)
        L.frame_ = {f->array()[0].number(), f->array()[1].number()};
    if (!(k > 0 && L.fno_ > .5 && L.frame_[0] > 0 && L.frame_[1] > 0 && L.reflectance_ >= 0 && L.reflectance_ < 1))
        return fail("A lens's scale, aperture, frame or reflectance is out of range.");
    L.half_diagonal_ = std::hypot(L.frame_[0], L.frame_[1]) / 2;
    std::vector<double> given(n, -1);
    double z = 0;
    for (size_t i = 0; i < n; ++i) {
        const JsonValue& s = surfaces->array()[i];
        Surface f;
        f.r = number(s, "r", 0) * k; f.t = i + 1 < n ? number(s, "t", -1) * k : 0; f.z = z; f.clear = 1e3;
        const JsonValue* glass = s.find("glass");
        f.air = !glass || glass->isNull();
        if (f.r == 0 || f.t < 0 || !dispersion(glass, f.cauchy)) return fail("A lens surface is not one that can be traced.");
        if (const JsonValue* c = s.find("clear")) given[i] = c->number() * k;
        z += f.t;
        L.surfaces_.push_back(f);
    }
    if (!L.surfaces_.back().air) return fail("The last surface is followed by air.");
    L.rear_ = L.surfaces_.back().z;
    const double after = number(*stop, "after", 0);
    if (!(after >= 1 && after < double(n)) || !L.surfaces_[size_t(after) - 1].air)
        return fail("The stop sits in an air space between two surfaces.");
    L.stop_after_ = size_t(after) - 1;
    const Surface& before = L.surfaces_[L.stop_after_];
    L.stop_z_ = before.z + (stop->find("at") ? number(*stop, "at", 0) * k : number(*stop, "fraction", .5) * before.t);

    if (const JsonValue* d = j.find("diaphragm")) {
        const JsonValue *chosen = d->find("default"), *versions = d->find("versions");
        if (versions && versions->isObject()) for (const auto& [id, v] : versions->members()) {
            Version made{id, number(v, "blades", 0), number(v, "rounding", 0), {}};
            if (const JsonValue* saw = v.find("saw"); saw && saw->isArray())
                for (const auto& at : saw->array())
                    if (at.isArray() && at.array().size() == 2) made.saw.push_back({at.array()[0].number(), at.array()[1].number()});
            if (chosen && chosen->isString() && chosen->string() == id) L.version_ = L.versions_.size();
            L.versions_.push_back(std::move(made));
        }
    }

    double ignored;
    if (!L.paraxial(false, L.focal_, L.back_focus_) || !L.paraxial(true, ignored, L.front_focus_) || L.focal_ <= 0)
        return fail("The surfaces do not form an image.");
    std::array<double, kMaxSurfaces> axial{};
    Ray edge{L.focal_ / L.fno_ / 2, 0, -5, 0, 0, 1};
    double crossing = 0;
    if (!L.trace(edge, kD, false, -1, &crossing, nullptr, axial.data())) return fail("The full-aperture axial ray does not pass.");
    L.stop_full_ = std::abs(crossing);
    for (size_t i = 0; i < n; ++i) L.surfaces_[i].clear = given[i] > 0 ? given[i] : axial[i] * 1.04;
    // The paraxial image of the stop: where a ray aimed at the axis there crosses the stop's centre. Linear.
    auto miss = [&](double at) {
        const double a = 1e-3, l = std::hypot(a, 1);
        Ray r{0, -a * (at + 5), -5, 0, a / l, 1 / l};
        double y = 0;
        L.trace(r, kD, false, -1, nullptr, &y);
        return y;
    };
    const double f0 = miss(0), f1 = miss(L.rear_);
    L.entrance_pupil_ = -f0 * L.rear_ / (f1 - f0);
    if (!std::isfinite(L.entrance_pupil_)) return fail("The stop has no image in front of the lens.");
    out = std::move(L);
    return true;
}

Opening TakingLens::opening(double f) const {
    Opening o;
    f = std::max(f, fno_);
    o.radius = stop_full_ * fno_ / f;
    if (f <= fno_ * 1.036 || versions_.empty()) return o;
    const Version& v = versions_[version_];
    o.blades = int(v.blades); o.rounding = v.rounding;
    if (o.blades < 3) { o.blades = 0; return o; }
    // The polygon keeps the circle's area.
    const double poly = o.blades / 2. * std::sin(2 * kPi / o.blades) / kPi;
    o.radius *= std::sqrt(1 / (poly * (1 - o.rounding) + o.rounding));
    if (!v.saw.empty()) {
        if (f <= v.saw.front()[0]) o.saw = v.saw.front()[1];
        else if (f >= v.saw.back()[0]) o.saw = v.saw.back()[1];
        else for (size_t i = 1; i < v.saw.size(); ++i) if (f <= v.saw[i][0]) {
            const auto &a = v.saw[i - 1], &b = v.saw[i];
            o.saw = a[1] + (b[1] - a[1]) * (f - a[0]) / (b[0] - a[0]);
            break;
        }
    }
    return o;
}

/// Axial white-light contrast at 20 lp/mm with the scene plane `distance` mm ahead of the front vertex.
/// On the axis everything is a circle: a ring that lands at radius q contributes J0(2 pi f q).
double TakingLens::contrast(double gap, double distance, double f_number) const {
    constexpr int kRings = 300;
    const double half = surfaces_.back().clear * 1.15, m = (gap + focal_ - back_focus_) / (distance + focal_ - front_focus_);
    const double stop = stop_full_ * fno_ / f_number;
    double sum = 0, weight = 0;
    for (int k = 0; k < kWavelengths; k += 2) {
        const auto& c = response()[k];
        const double white = (c[0] + c[1] + c[2]) / 3;
        for (int i = 0; i < kRings; ++i) {
            const double r = (i + .5) / kRings * half, l = std::hypot(r, gap);
            Ray ray{r, 0, rear_ + .001, r / l, 0, -gap / l};
            if (!trace(ray, wavelength(k), true, stop, nullptr, nullptr)) continue;
            const double q = ray.x + (-distance - ray.z) / ray.w * ray.u;
            sum += white * r * besselJ0(2 * kPi * 20 * m * q);
            weight += white * r;
        }
    }
    return weight > 0 ? std::abs(sum) / weight : 0;
}

double TakingLens::focus(double metres, double f_number) const {
    const double distance = std::max(metres * 1000 - entrance_pupil_, front_focus_ + 2.5 * focal_);
    double best = back_focus_ + focal_ * focal_ / (distance - front_focus_), h = .012 * focal_;
    for (int pass = 0; pass < 4; ++pass) {
        const int n = pass ? 13 : 49;
        double at = best, top = -1;
        std::array<double, 49> c{};
        const auto gap = [&](int i) { return best - h + 2 * h * i / (n - 1); };
        parallelFor(n, 2, [&](int a, int b) { for (int i = a; i < b; ++i) c[size_t(i)] = contrast(gap(i), distance, std::max(f_number, fno_)); });
        for (int i = 0; i < n; ++i) if (c[size_t(i)] > top) { top = c[size_t(i)]; at = gap(i); }
        best = at; h = 1.5 * 2 * h / (n - 1);
    }
    return best;
}

std::array<PupilBox, kHeights> TakingLens::pupilBoxes(double gap, double stop_radius) const {
    std::array<PupilBox, kHeights> out{};
    const double half = surfaces_.back().clear * 1.31, step = 2 * half / 152;
    parallelFor(kHeights, 2, [&](int from, int to) { for (int k = from; k < to; ++k) {
        const double r = reach() * k / (kHeights - 1);
        double x0 = 1e9, x1 = -1e9, y1 = -1;
        for (int iy = 0; iy < 77; ++iy) for (int ix = 0; ix < 153; ++ix) {
            const double x = -half + ix * step, y = iy * step, l = std::sqrt((x - r) * (x - r) + y * y + gap * gap);
            Ray ray{x, y, rear_ + .001, (x - r) / l, y / l, -gap / l};
            if (!trace(ray, kD, true, stop_radius, nullptr, nullptr)) continue;
            x0 = std::min(x0, x); x1 = std::max(x1, x); y1 = std::max(y1, y);
        }
        if (y1 >= 0) out[size_t(k)] = {float(x0 - 1.5 * step), float(x1 + 1.5 * step), float(y1 + 1.5 * step), 0};
    } });
    for (size_t k = 1; k < kHeights; ++k) if (out[k].y1 <= 0) out[k] = out[k - 1];
    return out;
}

std::vector<double> TakingLens::chiefTangents(double gap, int count) const {
    std::vector<double> out(size_t(count), 0.);
    const double half = surfaces_.back().clear * 1.31;
    constexpr int kRays = 401;
    for (int k = 1; k < count; ++k) {
        const double r = reach() * k / (count - 1);
        // The ray through the middle of the stop, between the two that straddle it; at the very edge,
        // the nearest that passes.
        double last_x = 0, last_t = 0, nearest = 1e9, found = -1, fallback = out[size_t(k) - 1];
        bool have = false;
        for (int i = 0; i < kRays && found < 0; ++i) {
            const double y = -half + 2 * half * i / (kRays - 1), l = std::hypot(y - r, gap);
            Ray ray{y, 0, rear_ + .001, (y - r) / l, 0, -gap / l};
            double x = 0;
            if (!trace(ray, kD, true, -1, &x, nullptr)) { have = false; continue; }
            const double t = std::abs(ray.u / ray.w);
            if (std::abs(x) < nearest) { nearest = std::abs(x); fallback = t; }
            if (have && (x < 0) != (last_x < 0)) found = last_t + (t - last_t) * last_x / (last_x - x);
            last_x = x; last_t = t; have = true;
        }
        out[size_t(k)] = std::max(found >= 0 ? found : fallback, out[size_t(k) - 1] + 1e-9);
    }
    return out;
}

std::vector<std::array<float, 4>> TakingLens::gpuSurfaces() const {
    std::vector<std::array<float, 4>> out;
    for (size_t i = surfaces_.size(); i-- > 0;) {
        const Surface& s = surfaces_[i];
        out.push_back({float(-1 / s.r), float(i ? surfaces_[i - 1].t : 0), float(s.clear * s.clear),
                       i == stop_after_ + 1 ? float(s.z - stop_z_) : -1.f});
    }
    return out;
}

std::vector<float> TakingLens::gpuIndices() const {
    std::vector<float> out;
    for (int k = 0; k < kWavelengths; ++k) {
        for (size_t i = surfaces_.size(); i-- > 0;) out.push_back(float(index(i, wavelength(k))));
        out.push_back(1);
    }
    return out;
}

std::vector<std::array<uint32_t, 2>> TakingLens::ghostPairs() const {
    std::vector<uint32_t> faces;
    const size_t n = surfaces_.size();
    for (size_t k = 0; k < n; ++k) {
        const size_t i = n - 1 - k;  // cemented faces do not reflect
        if (surfaces_[i].air || i == 0 || surfaces_[i - 1].air) faces.push_back(uint32_t(k));
    }
    std::vector<std::array<uint32_t, 2>> out;
    for (uint32_t i : faces) for (uint32_t j : faces) if (j < i) out.push_back({i, j});
    return out;
}

} // namespace film::portrait
