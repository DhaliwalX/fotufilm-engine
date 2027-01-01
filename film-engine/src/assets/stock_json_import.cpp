// Run-time port of the film-stock path of tools/ffpack_import.py (see stock_json_import.hpp).
//
// PARITY RULES. This file reproduces the Python importer's double-precision arithmetic step by
// step, so that the single-stock pack built here carries the same float32 values as a pack the
// offline importer builds from the same document. When editing, keep in mind:
//   * Evaluation order matters. Expressions keep the reference's association, and floating-point
//     contraction (fused multiply-add) is disabled for this translation unit.
//   * `sum(...)` in the reference is Python's built-in, which since Python 3.12 is a Neumaier
//     compensated sum; PySum reproduces that. (A pack built by an older Python uses plain
//     left-to-right addition and can differ from this port in the last float32 bit.)
//   * `round(x, n)` in the reference is correctly rounded decimal rounding; pyRound reproduces it.
//   * `a ** b` in the reference always reaches the C library's pow(); libmPow keeps the compiler
//     from substituting a different routine (exp10, x*x) for it.
// Any change to the reference importer's film-stock path must be mirrored here.

#include "film/assets/stock_json_import.hpp"

#include "film/assets/film_assets_generated.h"
#include "film/assets/json_value.hpp"

#include <algorithm>
#include <array>
#include <cfloat>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <limits>
#include <utility>

#if defined(__APPLE__)
#include <xlocale.h>
#endif
#include <clocale>

#if defined(__clang__)
#pragma STDC FP_CONTRACT OFF
#endif

namespace film::assets {

namespace {

constexpr int    kBands = 81;
constexpr double kLn10  = 2.302585092994046; // math.log(10.0)

using Spec  = std::vector<double>; // Always kBands long once validated
using Spec3 = std::array<Spec, 3>;

// Exact CIE D65 on 380..780 nm (5 nm), as tabulated by the reference importer.
constexpr double kD65[kBands] = {
    49.9755, 52.3118, 54.6482, 68.7015, 82.7549, 87.1204, 91.486, 92.4589,
    93.4318, 90.057, 86.6823, 95.7736, 104.865, 110.936, 117.008, 117.41,
    117.812, 116.336, 114.861, 115.392, 115.923, 112.367, 108.811, 109.082,
    109.354, 108.578, 107.802, 106.296, 104.79, 106.239, 107.689, 106.047,
    104.405, 104.225, 104.046, 102.023, 100.0, 98.1671, 96.3342, 96.0611,
    95.788, 92.2368, 88.6856, 89.3459, 90.0062, 89.8026, 89.5991, 88.6489,
    87.6987, 85.4936, 83.2886, 83.4939, 83.6992, 81.863, 80.0268, 80.1207,
    80.2146, 81.2462, 82.2778, 80.281, 78.2842, 74.0027, 69.7213, 70.6652,
    71.6091, 72.979, 74.349, 67.9765, 61.604, 65.7448, 69.8856, 72.4863,
    75.087, 69.3398, 63.5927, 55.0054, 46.4182, 56.6118, 66.8054, 65.0941,
    63.3828,
};

double wavelength(int i) noexcept { return 380.0 + 5.0 * static_cast<double>(i); }

// ---------------------------------------------------------------------------------------------
// Python arithmetic primitives
// ---------------------------------------------------------------------------------------------

// pow() exactly as the C library computes it for run-time operands.
double libmPow(double base, double exponent) noexcept {
    volatile double b = base;
    volatile double e = exponent;
    return std::pow(b, e);
}

// Python's max(a, b) / min(a, b) for two floats: the first argument wins ties.
double pyMax(double a, double b) noexcept { return (b > a) ? b : a; }
double pyMin(double a, double b) noexcept { return (b < a) ? b : a; }

double pyMaxOf(const Spec& v) noexcept {
    double m = v.empty() ? 0.0 : v[0];
    for (size_t i = 1; i < v.size(); ++i) m = pyMax(m, v[i]);
    return m;
}

// Python's built-in sum() over floats (3.12+): integer zero start, then Neumaier compensation.
class PySum {
public:
    void add(double x) noexcept {
        if (first_) {
            f_ = 0.0 + x;
            first_ = false;
            return;
        }
        const double t = f_ + x;
        if (std::fabs(f_) >= std::fabs(x)) {
            c_ += (f_ - t) + x;
        } else {
            c_ += (x - t) + f_;
        }
        f_ = t;
    }
    double value() const noexcept {
        if (first_) return 0.0;
        double r = f_;
        if (c_ != 0.0 && std::isfinite(c_)) r += c_;
        return r;
    }
private:
    bool   first_ = true;
    double f_     = 0.0;
    double c_     = 0.0;
};

// Python's round(x, ndigits) for a finite float and small non-negative ndigits: the exact binary
// value is rounded half-to-even to `ndigits` decimals, then read back as the nearest double.
double pyRound(double x, int ndigits) noexcept {
    if (!std::isfinite(x)) return x;
    char buf[400];
#if defined(__APPLE__)
    const int n = snprintf_l(buf, sizeof(buf), nullptr, "%.*f", ndigits, x);
#else
    const int n = std::snprintf(buf, sizeof(buf), "%.*f", ndigits, x);
#endif
    if (n <= 0 || static_cast<size_t>(n) >= sizeof(buf)) return x;
#if !defined(__APPLE__)
    // A numeric locale may print another decimal point; read the text back the same way.
    const char* dp = std::localeconv() ? std::localeconv()->decimal_point : nullptr;
    if (dp && !(dp[0] == '.' && dp[1] == '\0')) return std::strtod(buf, nullptr);
#endif
    return parseDoubleCLocale(buf, nullptr);
}

double softplus(double x) noexcept {
    if (x > 30.0) return x;
    if (x < -30.0) return 0.0;
    return std::log1p(std::exp(x));
}

// ---------------------------------------------------------------------------------------------
// Import context: first error wins; no exceptions (the engine also builds where they are off).
// ---------------------------------------------------------------------------------------------
struct Ctx {
    std::string               error;
    std::vector<std::string>* warnings = nullptr;
    std::vector<std::string>* ignored  = nullptr;

    bool ok() const noexcept { return error.empty(); }
    void fail(std::string msg) { if (error.empty()) error = std::move(msg); }
    void warn(std::string msg) { if (warnings) warnings->push_back(std::move(msg)); }
};

// Absent keys and explicit nulls are the same thing to the reference's `.get()` call sites.
const JsonValue* member(const JsonValue& obj, std::string_view key) noexcept {
    const JsonValue* v = obj.find(key);
    return (v && !v->isNull()) ? v : nullptr;
}

// Python truthiness of a JSON value (drives the reference's `x or default` expressions).
bool truthy(const JsonValue* v) noexcept {
    if (!v) return false;
    switch (v->kind()) {
        case JsonValue::Kind::Null:   return false;
        case JsonValue::Kind::Bool:   return v->boolean();
        case JsonValue::Kind::Number: return v->number() != 0.0;
        case JsonValue::Kind::String: return !v->string().empty();
        case JsonValue::Kind::Array:  return !v->array().empty();
        case JsonValue::Kind::Object: return !v->members().empty();
    }
    return false;
}

double requireNumber(Ctx& ctx, const JsonValue* v, const std::string& path) {
    if (!v) { ctx.fail("missing required field '" + path + "'"); return 0.0; }
    if (!v->isNumber()) { ctx.fail("field '" + path + "' must be a number"); return 0.0; }
    return v->number();
}

// float(obj.get(key) or fallback)
double numberOr(Ctx& ctx, const JsonValue& obj, std::string_view key, double fallback, const std::string& path) {
    const JsonValue* v = member(obj, key);
    if (!truthy(v)) return fallback;
    return requireNumber(ctx, v, path);
}

// float(obj.get(key)) if present else fallback
double numberIfPresent(Ctx& ctx, const JsonValue& obj, std::string_view key, double fallback, const std::string& path) {
    const JsonValue* v = member(obj, key);
    if (!v) return fallback;
    return requireNumber(ctx, v, path);
}

bool boolField(Ctx& ctx, const JsonValue& obj, std::string_view key, const std::string& path) {
    const JsonValue* v = member(obj, key);
    if (!v) return false;
    if (v->isBool()) return v->boolean();
    if (v->isNumber()) return v->number() != 0.0;
    ctx.fail("field '" + path + "' must be true or false");
    return false;
}

Spec requireNumberList(Ctx& ctx, const JsonValue* v, const std::string& path) {
    Spec out;
    if (!v) { ctx.fail("missing required field '" + path + "'"); return out; }
    if (!v->isArray()) { ctx.fail("field '" + path + "' must be an array of numbers"); return out; }
    out.reserve(v->array().size());
    for (const JsonValue& e : v->array()) {
        if (!e.isNumber()) { ctx.fail("field '" + path + "' must hold only numbers"); return {}; }
        out.push_back(e.number());
    }
    return out;
}

// [float(x) for x in (obj.get(key) or fallback)]
Spec numberListOr(Ctx& ctx, const JsonValue& obj, std::string_view key, const Spec& fallback, const std::string& path) {
    const JsonValue* v = member(obj, key);
    if (!truthy(v)) return fallback;
    return requireNumberList(ctx, v, path);
}

Spec requireSpectrum(Ctx& ctx, const JsonValue* v, const std::string& path) {
    Spec out = requireNumberList(ctx, v, path);
    if (ctx.ok() && out.size() != static_cast<size_t>(kBands)) {
        ctx.fail("field '" + path + "' has " + std::to_string(out.size()) +
                 " samples; expected 81 (380...780 nm at 5 nm)");
        out.clear();
    }
    return out;
}

Spec3 requireSpectra3(Ctx& ctx, const JsonValue& obj, std::string_view key, const std::string& path) {
    Spec3 out;
    const JsonValue* v = member(obj, key);
    if (!v) { ctx.fail("missing required field '" + path + "'"); return out; }
    if (!v->isArray() || v->array().size() != 3) {
        ctx.fail("field '" + path + "' must hold 3 layers, in R, G, B order");
        return out;
    }
    for (int c = 0; c < 3 && ctx.ok(); ++c) {
        out[static_cast<size_t>(c)] = requireSpectrum(ctx, &v->array()[static_cast<size_t>(c)],
                                                      path + "[" + std::to_string(c) + "]");
    }
    return out;
}

// ---------------------------------------------------------------------------------------------
// Spectral helpers (reference: asymmetric_gaussian_81 ... family_dyes_81)
// ---------------------------------------------------------------------------------------------
Spec asymmetricGaussian81(double peak, double left_sigma, double right_sigma) {
    Spec out(kBands);
    for (int i = 0; i < kBands; ++i) {
        const double wl  = wavelength(i);
        const double sig = (wl < peak) ? left_sigma : right_sigma;
        const double x   = (wl - peak) / pyMax(sig, 1.0);
        out[static_cast<size_t>(i)] = std::exp(-0.5 * x * x);
    }
    return out;
}

// Continue a measured sensitivity trace past its printed wavelength bounds (3 decades, >= 0.05/nm).
Spec continuedTails81(const Spec& layer) {
    const double peak = pyMaxOf(layer);
    if (peak <= 0.0) return layer;
    std::vector<int> support;
    for (int i = 0; i < kBands; ++i) if (layer[static_cast<size_t>(i)] > 0.0) support.push_back(i);
    if (support.size() < 2) return layer;
    const int low = support.front(), high = support.back();
    const double step = 5.0;
    const double minDecay = 0.05;
    const double cutoff = std::log10(peak) - 3.0;
    Spec res = layer;

    auto decay = [&](int edge, int inward) -> double {
        const int reach = 6; // 30 nm / 5 nm
        const int anchor = (inward > 0) ? std::min(high, edge + reach) : std::max(low, edge - reach);
        if (anchor == edge || layer[static_cast<size_t>(anchor)] <= 0.0 || layer[static_cast<size_t>(edge)] <= 0.0) {
            return minDecay;
        }
        const double rise = std::log10(layer[static_cast<size_t>(edge)]) - std::log10(layer[static_cast<size_t>(anchor)]);
        const double span = static_cast<double>(std::abs(edge - anchor)) * step;
        return pyMax(-rise / span, minDecay);
    };

    if (high < kBands - 1) {
        const double rate = decay(high, -1);
        double val = std::log10(layer[static_cast<size_t>(high)]);
        for (int i = high + 1; i < kBands; ++i) {
            val -= rate * step;
            res[static_cast<size_t>(i)] = (val > cutoff) ? libmPow(10.0, val) : 0.0;
        }
    }
    if (low > 0) {
        const double rate = decay(low, 1);
        double val = std::log10(layer[static_cast<size_t>(low)]);
        for (int i = low - 1; i >= 0; --i) {
            val -= rate * step;
            res[static_cast<size_t>(i)] = (val > cutoff) ? libmPow(10.0, val) : 0.0;
        }
    }
    return res;
}

Spec normalizeSensitivityD65(const Spec& layer) {
    PySum integral;
    for (int i = 0; i < kBands; ++i) integral.add(layer[static_cast<size_t>(i)] * kD65[i]);
    const double denom = pyMax(integral.value(), 1e-12);
    Spec out(kBands);
    for (int i = 0; i < kBands; ++i) out[static_cast<size_t>(i)] = layer[static_cast<size_t>(i)] / denom;
    return out;
}

Spec3 partitionDyes81(Spec3 out) {
    for (size_t i = 0; i < static_cast<size_t>(kBands); ++i) {
        const double s = pyMax(out[0][i] + out[1][i] + out[2][i], 1e-12);
        for (size_t c = 0; c < 3; ++c) out[c][i] /= s;
    }
    return out;
}

Spec3 familyDyes81(Ctx& ctx, const std::string& family) {
    if (family == "monochrome") {
        const Spec third(kBands, 1.0 / 3.0);
        return {third, third, third};
    }
    struct Family { const char* name; double centers[3]; double widths[3]; double floor; };
    static const Family table[] = {
        {"kodakNegative",  {665.0, 548.0, 445.0}, {64.0, 50.0, 45.0}, 0.035},
        {"fujiNegative",   {675.0, 545.0, 445.0}, {58.0, 46.0, 42.0}, 0.025},
        {"motionNegative", {670.0, 550.0, 445.0}, {56.0, 45.0, 40.0}, 0.018},
        {"kodachrome",     {650.0, 535.0, 440.0}, {50.0, 42.0, 38.0}, 0.012},
    };
    const Family* fam = nullptr;
    for (const Family& f : table) if (family == f.name) fam = &f;
    if (!fam) {
        ctx.warn("spectral.dyeFamily '" + family + "' is not a known dye family; using kodakNegative");
        fam = &table[0];
    }
    Spec3 raw;
    for (size_t c = 0; c < 3; ++c) {
        const Spec g = asymmetricGaussian81(fam->centers[c], fam->widths[c], fam->widths[c]);
        raw[c].resize(kBands);
        for (size_t i = 0; i < static_cast<size_t>(kBands); ++i) raw[c][i] = libmPow(g[i] + fam->floor, 6.0);
    }
    return partitionDyes81(std::move(raw));
}

// ---------------------------------------------------------------------------------------------
// ISO 5-3 Status A weights and the small solvers (reference: build_log10_band_81 ... solve_nxn)
// ---------------------------------------------------------------------------------------------
struct BandPoint { double nm; double log10v; };

// Interpolates a 10 nm log10 spectral-product table (peak = 5.000) linearly in transmittance onto 5 nm.
Spec buildLog10Band81(const BandPoint* pts, size_t n) {
    Spec out(kBands, 0.0);
    for (int i = 0; i < kBands; ++i) {
        const double wl = wavelength(i);
        if (wl < pts[0].nm || wl > pts[n - 1].nm) continue;
        for (size_t k = 0; k + 1 < n; ++k) {
            if (wl <= pts[k + 1].nm) {
                const double t  = (wl - pts[k].nm) / (pts[k + 1].nm - pts[k].nm);
                const double lo = libmPow(10.0, pts[k].log10v - 5.0);
                const double hi = libmPow(10.0, pts[k + 1].log10v - 5.0);
                out[static_cast<size_t>(i)] = lo + t * (hi - lo);
                break;
            }
        }
    }
    PySum s;
    for (double v : out) s.add(v);
    const double total = s.value();
    for (double& v : out) v = v / total;
    return out;
}

// ISO 5-3 Status A spectral products (red, green, blue), as tabulated by the reference importer.
const Spec3& statusAWeights81() {
    static const Spec3 weights = []() {
        static const BandPoint r[] = {{600,2.568},{610,4.638},{620,5.000},{630,4.871},{640,4.604},
                                      {650,4.286},{660,3.900},{670,3.551},{680,3.165},{690,2.776},
                                      {700,2.383},{710,1.970},{720,1.551},{730,1.141},{740,0.741},{750,0.341}};
        static const BandPoint g[] = {{500,1.650},{510,3.822},{520,4.782},{530,5.000},{540,4.906},
                                      {550,4.644},{560,4.221},{570,3.609},{580,2.766},{590,1.579}};
        static const BandPoint b[] = {{420,3.602},{430,4.819},{440,5.000},{450,4.912},{460,4.620},
                                      {470,4.040},{480,2.989},{490,1.566},{500,0.165}};
        return Spec3{buildLog10Band81(r, std::size(r)), buildLog10Band81(g, std::size(g)),
                     buildLog10Band81(b, std::size(b))};
    }();
    return weights;
}

using Vec3 = std::array<double, 3>;
using Mat3 = std::array<Vec3, 3>;

// Cramer's rule, term for term as the reference writes it. Returns false for a singular system.
bool solve3x3(const Mat3& A, const Vec3& b, Vec3& x) noexcept {
    const double a00 = A[0][0], a01 = A[0][1], a02 = A[0][2];
    const double a10 = A[1][0], a11 = A[1][1], a12 = A[1][2];
    const double a20 = A[2][0], a21 = A[2][1], a22 = A[2][2];
    const double det = (a00 * (a11 * a22 - a12 * a21)
                        - a01 * (a10 * a22 - a12 * a20)
                        + a02 * (a10 * a21 - a11 * a20));
    if (det == 0.0 || !std::isfinite(det)) return false;
    x[0] = (b[0] * (a11 * a22 - a12 * a21) - a01 * (b[1] * a22 - a12 * b[2]) + a02 * (b[1] * a21 - a11 * b[2])) / det;
    x[1] = (a00 * (b[1] * a22 - a12 * b[2]) - b[0] * (a10 * a22 - a12 * a20) + a02 * (a10 * b[2] - b[1] * a20)) / det;
    x[2] = (a00 * (a11 * b[2] - b[1] * a21) - a01 * (a10 * b[2] - b[1] * a20) + b[0] * (a10 * a21 - a11 * a20)) / det;
    return true;
}

// Gaussian elimination with partial pivoting for systems of up to 4 unknowns.
// Returns false where the reference returns None (pivot below 1e-12).
bool solveNxN(const double* A, const double* b, int n, double* x) noexcept {
    double M[4][5];
    for (int i = 0; i < n; ++i) {
        for (int k = 0; k < n; ++k) M[i][k] = A[i * n + k];
        M[i][n] = b[i];
    }
    for (int col = 0; col < n; ++col) {
        int piv = col;
        for (int r = col + 1; r < n; ++r) {
            if (std::fabs(M[r][col]) > std::fabs(M[piv][col])) piv = r;
        }
        if (std::fabs(M[piv][col]) < 1e-12) return false;
        if (piv != col) {
            for (int k = 0; k <= n; ++k) std::swap(M[col][k], M[piv][k]);
        }
        for (int r = col + 1; r < n; ++r) {
            const double f = M[r][col] / M[col][col];
            for (int k = col; k <= n; ++k) M[r][k] -= f * M[col][k];
        }
    }
    for (int r = n - 1; r >= 0; --r) {
        PySum acc;
        for (int k = r + 1; k < n; ++k) acc.add(M[r][k] * x[k]);
        const double s = M[r][n] - acc.value();
        x[r] = s / M[r][r];
    }
    return true;
}

// Active-set non-negative Status A unmixer (reference: unmix_status_a_nonneg).
struct StatusAUnmixer {
    const Spec3& unit_dyes;
    const Spec&  base_mask;
    const Spec3& sa;
    Vec3         base_g{};

    StatusAUnmixer(const Spec3& dyes, const Spec& base, const Spec3& weights)
        : unit_dyes(dyes), base_mask(base), sa(weights) {
        for (size_t c = 0; c < 3; ++c) {
            PySum s;
            for (size_t i = 0; i < static_cast<size_t>(kBands); ++i) s.add(sa[c][i] * std::exp(-base_mask[i] * kLn10));
            base_g[c] = -std::log10(pyMax(s.value(), 1e-30));
        }
    }

    void evalGJac(const Vec3& x, Vec3& g, Mat3* J) const noexcept {
        Vec3 s{0.0, 0.0, 0.0};
        Mat3 num{};
        for (size_t i = 0; i < static_cast<size_t>(kBands); ++i) {
            const double tot = base_mask[i] + x[0] * unit_dyes[0][i] + x[1] * unit_dyes[1][i] + x[2] * unit_dyes[2][i];
            const double T = std::exp(-tot * kLn10);
            for (size_t c = 0; c < 3; ++c) {
                const double wt = sa[c][i] * T;
                s[c] += wt;
                num[c][0] += wt * unit_dyes[0][i];
                num[c][1] += wt * unit_dyes[1][i];
                num[c][2] += wt * unit_dyes[2][i];
            }
        }
        for (size_t c = 0; c < 3; ++c) g[c] = -std::log10(pyMax(s[c], 1e-30));
        if (J) {
            for (size_t c = 0; c < 3; ++c)
                for (size_t k = 0; k < 3; ++k) (*J)[c][k] = num[c][k] / pyMax(s[c], 1e-30);
        }
    }

    // Returns the maximum residual; writes the solved dye amounts into `d`.
    double unmix(const Vec3& target_net, Vec3& d) const noexcept {
        Vec3 target_g;
        for (size_t c = 0; c < 3; ++c) target_g[c] = base_g[c] + target_net[c];
        d = {0.0, 0.0, 0.0};
        const double reg = 1e-10;

        for (int iter = 0; iter < 35; ++iter) {
            Vec3 cur_g;
            Mat3 J;
            evalGJac(d, cur_g, &J);
            Vec3 res;
            for (size_t c = 0; c < 3; ++c) res[c] = cur_g[c] - target_g[c];
            if (pyMax(pyMax(std::fabs(res[0]), std::fabs(res[1])), std::fabs(res[2])) < 1e-10) break;

            Vec3 rhs;
            for (size_t c = 0; c < 3; ++c) {
                PySum s;
                for (size_t k = 0; k < 3; ++k) s.add(J[c][k] * d[k]);
                rhs[c] = s.value() - res[c];
            }
            double N[9];
            for (size_t r = 0; r < 3; ++r) {
                for (size_t c = 0; c < 3; ++c) {
                    PySum s;
                    for (size_t k = 0; k < 3; ++k) s.add(J[k][r] * J[k][c]);
                    N[r * 3 + c] = s.value() + ((r == c) ? reg : 0.0);
                }
            }
            double g_vec[3];
            for (size_t r = 0; r < 3; ++r) {
                PySum s;
                for (size_t k = 0; k < 3; ++k) s.add(J[k][r] * rhs[k]);
                g_vec[r] = s.value() + reg * d[r];
            }

            auto obj = [&](const Vec3& x) noexcept -> double {
                PySum e;
                for (size_t k = 0; k < 3; ++k) {
                    PySum inner;
                    for (size_t c = 0; c < 3; ++c) inner.add(J[k][c] * x[c]);
                    e.add(libmPow(inner.value() - rhs[k], 2.0));
                }
                PySum pen;
                for (size_t c = 0; c < 3; ++c) pen.add(libmPow(x[c] - d[c], 2.0));
                return e.value() + reg * pen.value();
            };

            Vec3 cand{0.0, 0.0, 0.0};
            double sol[3];
            bool solved = solveNxN(N, g_vec, 3, sol);
            if (solved) cand = {sol[0], sol[1], sol[2]};
            if (!solved || cand[0] < 0.0 || cand[1] < 0.0 || cand[2] < 0.0) {
                Vec3 best{0.0, 0.0, 0.0};
                double best_o = obj(best);
                for (int mask = 1; mask < 7; ++mask) {
                    int idx[3];
                    int m = 0;
                    for (int i = 0; i < 3; ++i) if (mask & (1 << i)) idx[m++] = i;
                    double subN[9], subG[3], subX[3];
                    for (int r = 0; r < m; ++r) {
                        for (int c = 0; c < m; ++c) subN[r * m + c] = N[idx[r] * 3 + idx[c]];
                        subG[r] = g_vec[idx[r]];
                    }
                    if (!solveNxN(subN, subG, m, subX)) continue;
                    bool nonneg = true;
                    for (int j = 0; j < m; ++j) if (!(subX[j] >= 0.0)) nonneg = false;
                    if (!nonneg) continue;
                    Vec3 x_try{0.0, 0.0, 0.0};
                    for (int j = 0; j < m; ++j) x_try[static_cast<size_t>(idx[j])] = subX[j];
                    const double o = obj(x_try);
                    if (o < best_o) { best_o = o; best = x_try; }
                }
                cand = best;
            }

            Vec3 step;
            for (size_t c = 0; c < 3; ++c) step[c] = cand[c] - d[c];
            if (pyMax(pyMax(std::fabs(step[0]), std::fabs(step[1])), std::fabs(step[2])) < 1e-11) break;
            PySum cur;
            for (size_t c = 0; c < 3; ++c) cur.add(res[c] * res[c]);
            const double cur_err2 = cur.value();
            double alpha = 1.0;
            bool accepted = false;
            for (int ls = 0; ls < 16; ++ls) {
                Vec3 trial;
                for (size_t c = 0; c < 3; ++c) trial[c] = pyMax(0.0, d[c] + alpha * step[c]);
                Vec3 tg;
                evalGJac(trial, tg, nullptr);
                PySum e;
                for (size_t c = 0; c < 3; ++c) e.add(libmPow(tg[c] - target_g[c], 2.0));
                if (e.value() < cur_err2) {
                    d = trial;
                    accepted = true;
                    break;
                }
                alpha *= 0.5;
            }
            if (!accepted) break;
        }
        Vec3 final_g;
        evalGJac(d, final_g, nullptr);
        double max_err = std::fabs(final_g[0] - target_g[0]);
        for (size_t c = 1; c < 3; ++c) max_err = pyMax(max_err, std::fabs(final_g[c] - target_g[c]));
        return max_err;
    }
};

// Smooth strictly-positive clear-base spectrum whose Status A reading equals target_dmin.
Spec fitSmoothStatusABase(Ctx& ctx, const Vec3& target_dmin) {
    const Spec3& sa = statusAWeights81();
    Spec3 B;
    B[0].assign(kBands, 1.0);
    B[1].resize(kBands);
    B[2].resize(kBands);
    for (int i = 0; i < kBands; ++i) {
        const double wl = wavelength(i);
        B[1][static_cast<size_t>(i)] = std::exp(-0.5 * libmPow((wl - 440.0) / 45.0, 2.0));
        B[2][static_cast<size_t>(i)] = std::exp(-0.5 * libmPow((wl - 635.0) / 55.0, 2.0));
    }
    Vec3 coeffs{0.06, 0.055, 0.015};
    for (int iter = 0; iter < 25; ++iter) {
        Spec T(kBands);
        for (size_t i = 0; i < static_cast<size_t>(kBands); ++i) {
            const double D = coeffs[0] * B[0][i] + coeffs[1] * B[1][i] + coeffs[2] * B[2][i];
            T[i] = std::exp(-D * kLn10);
        }
        Vec3 res{0.0, 0.0, 0.0};
        Mat3 J{};
        for (size_t c = 0; c < 3; ++c) {
            PySum s;
            for (size_t i = 0; i < static_cast<size_t>(kBands); ++i) s.add(sa[c][i] * T[i]);
            const double sv = s.value();
            res[c] = -std::log10(pyMax(sv, 1e-30)) - target_dmin[c];
            for (size_t k = 0; k < 3; ++k) {
                PySum j;
                for (size_t i = 0; i < static_cast<size_t>(kBands); ++i) j.add(sa[c][i] * T[i] * B[k][i]);
                J[c][k] = j.value() / pyMax(sv, 1e-30);
            }
        }
        if (pyMax(pyMax(std::fabs(res[0]), std::fabs(res[1])), std::fabs(res[2])) < 1e-12) break;
        Vec3 step;
        if (!solve3x3(J, res, step)) {
            ctx.fail("could not fit a film base to the curves' minimum densities (singular system)");
            return Spec(kBands, 0.0);
        }
        for (size_t k = 0; k < 3; ++k) coeffs[k] = coeffs[k] - step[k];
    }
    Spec out(kBands);
    for (size_t i = 0; i < static_cast<size_t>(kBands); ++i) {
        out[i] = coeffs[0] * B[0][i] + coeffs[1] * B[1][i] + coeffs[2] * B[2][i];
    }
    return out;
}

// ---------------------------------------------------------------------------------------------
// Characteristic curves (reference: interp_curve, eval_curve_spec, curve_spec_dmax)
// ---------------------------------------------------------------------------------------------
struct CurveSpec {
    double dMin = 0.0;
    bool   sampled = false;
    Spec   xs, ys;
    double gamma = 0.0, toe = 0.0, toeWidth = 0.0, shoulder = 0.0, shoulderWidth = 0.0;
    bool   secondary = false;
    double sGamma = 0.0, sToe = 0.0, sToeWidth = 0.0, sShoulder = 0.0, sShoulderWidth = 0.0;
};

CurveSpec parseCurveSpec(Ctx& ctx, const JsonValue& v, const std::string& path) {
    CurveSpec out;
    if (!v.isObject()) { ctx.fail("field '" + path + "' must be an object"); return out; }
    out.dMin = requireNumber(ctx, member(v, "dMin"), path + ".dMin");
    if (const JsonValue* s = member(v, "sampled")) {
        if (!s->isObject()) { ctx.fail("field '" + path + ".sampled' must be an object"); return out; }
        out.sampled = true;
        out.xs = requireNumberList(ctx, member(*s, "logExposure"), path + ".sampled.logExposure");
        out.ys = requireNumberList(ctx, member(*s, "density"), path + ".sampled.density");
        if (!ctx.ok()) return out;
        if (out.xs.empty() || out.xs.size() != out.ys.size()) {
            ctx.fail("field '" + path + ".sampled' needs logExposure and density arrays of equal, non-zero length");
            return out;
        }
        for (size_t i = 1; i < out.xs.size(); ++i) {
            if (!(out.xs[i] >= out.xs[i - 1])) {
                ctx.fail("field '" + path + ".sampled.logExposure' must be in ascending order");
                return out;
            }
        }
        return out;
    }
    out.gamma         = requireNumber(ctx, member(v, "gamma"), path + ".gamma");
    out.toe           = requireNumber(ctx, member(v, "toe"), path + ".toe");
    out.toeWidth      = requireNumber(ctx, member(v, "toeWidth"), path + ".toeWidth");
    out.shoulder      = requireNumber(ctx, member(v, "shoulder"), path + ".shoulder");
    out.shoulderWidth = requireNumber(ctx, member(v, "shoulderWidth"), path + ".shoulderWidth");
    if (const JsonValue* sec = member(v, "secondary")) {
        if (!sec->isObject()) { ctx.fail("field '" + path + ".secondary' must be an object"); return out; }
        out.secondary      = true;
        out.sGamma         = requireNumber(ctx, member(*sec, "gamma"), path + ".secondary.gamma");
        out.sToe           = requireNumber(ctx, member(*sec, "toe"), path + ".secondary.toe");
        out.sToeWidth      = requireNumber(ctx, member(*sec, "toeWidth"), path + ".secondary.toeWidth");
        out.sShoulder      = requireNumber(ctx, member(*sec, "shoulder"), path + ".secondary.shoulder");
        out.sShoulderWidth = requireNumber(ctx, member(*sec, "shoulderWidth"), path + ".secondary.shoulderWidth");
    }
    return out;
}

std::vector<CurveSpec> parseCurveList(Ctx& ctx, const JsonValue* v, const std::string& path, size_t needed) {
    std::vector<CurveSpec> out;
    if (!v) { ctx.fail("missing required field '" + path + "'"); return out; }
    if (!v->isArray()) { ctx.fail("field '" + path + "' must be an array of curves"); return out; }
    if (v->array().size() < needed) {
        ctx.fail("field '" + path + "' has " + std::to_string(v->array().size()) + " curves; expected " +
                 std::to_string(needed == 1 ? size_t{1} : needed) + (needed == 1 ? " or more" : ""));
        return out;
    }
    const size_t n = std::min(v->array().size(), size_t{3});
    for (size_t i = 0; i < n && ctx.ok(); ++i) {
        out.push_back(parseCurveSpec(ctx, v->array()[i], path + "[" + std::to_string(i) + "]"));
    }
    return out;
}

double interpCurve(const Spec& xs, const Spec& ys, double x) noexcept {
    if (x <= xs.front()) return ys.front();
    if (x >= xs.back()) return ys.back();
    size_t lo = 0, hi = xs.size() - 1;
    while (hi - lo > 1) {
        const size_t mid = (lo + hi) / 2;
        if (xs[mid] <= x) lo = mid; else hi = mid;
    }
    const double t = (x - xs[lo]) / pyMax(xs[hi] - xs[lo], 1e-12);
    return ys[lo] + t * (ys[hi] - ys[lo]);
}

// Sampled takes precedence; else analytic plus the optional secondary speed group.
double evalCurveSpec(const CurveSpec& c, double lh) noexcept {
    if (c.sampled) return interpCurve(c.xs, c.ys, lh);
    const double tw = pyMax(c.toeWidth, 1e-6);
    const double sw = pyMax(c.shoulderWidth, 1e-6);
    const double t = tw * softplus((lh - c.toe) / tw);
    const double s = sw * softplus((lh - c.shoulder) / sw);
    double val = c.dMin + c.gamma * pyMin(pyMax(t - s, 0.0), c.shoulder - c.toe);
    if (c.secondary) {
        const double stw = pyMax(c.sToeWidth, 1e-6);
        const double ssw = pyMax(c.sShoulderWidth, 1e-6);
        const double st = stw * softplus((lh - c.sToe) / stw);
        const double ss = ssw * softplus((lh - c.sShoulder) / ssw);
        val += c.sGamma * pyMin(pyMax(st - ss, 0.0), c.sShoulder - c.sToe);
    }
    return val;
}

double curveSpecDmax(const CurveSpec& c) noexcept {
    if (c.sampled) return pyMaxOf(c.ys);
    double dmax = c.dMin + c.gamma * (c.shoulder - c.toe);
    if (c.secondary) dmax += c.sGamma * (c.sShoulder - c.sToe);
    return dmax;
}

// Cubic neutral alignment for integral instant reflection prints (reference: fit_cubic_neutral_basis).
std::array<std::array<double, 4>, 3> fitCubicNeutralBasis(const std::vector<CurveSpec>& curves, bool is_reversal) {
    double normal[3][16] = {};
    double moment[3][4]  = {};
    const int nSteps = 91;
    for (int i = 0; i < nSteps; ++i) {
        const double lh = -1.5 + 2.25 * static_cast<double>(i) / static_cast<double>(nSteps - 1);
        double dens[3];
        for (size_t c = 0; c < 3; ++c) {
            const double formed = evalCurveSpec(curves[c], lh);
            dens[c] = is_reversal ? (curves[c].dMin + curveSpecDmax(curves[c]) - formed) : formed;
        }
        PySum ds;
        for (double d : dens) ds.add(d);
        const double neutral = ds.value() / 3.0;
        const double w = libmPow(10.0, -neutral);
        for (size_t c = 0; c < 3; ++c) {
            const double d = dens[c];
            const double terms[4] = {1.0, d, d * d, d * d * d};
            for (int r = 0; r < 4; ++r) {
                for (int col = 0; col < 4; ++col) normal[c][r * 4 + col] += w * terms[r] * terms[col];
                moment[c][r] += w * terms[r] * neutral;
            }
        }
    }
    std::array<std::array<double, 4>, 3> coeffs{};
    for (size_t c = 0; c < 3; ++c) {
        double sol[4];
        if (solveNxN(normal[c], moment[c], 4, sol)) {
            coeffs[c] = {sol[0], sol[1], sol[2], sol[3]};
        } else {
            coeffs[c] = {0.0, 1.0, 0.0, 0.0};
        }
    }
    return coeffs;
}

// ---------------------------------------------------------------------------------------------
// Stock-level tables (reference: kGaugePresets, kKnownStockISO, infer_stock_iso)
// ---------------------------------------------------------------------------------------------
struct GaugePreset { const char* id; double w, h, thickness_um, n; };

const GaugePreset kGaugePresets[] = {
    {"8mm",          4.88,  3.68,  135.0, 1.49},
    {"super8",       5.79,  4.01,  135.0, 1.49},
    {"16mm",         12.50, 7.40,  135.0, 1.49},
    {"standard16",   10.26, 7.49,  135.0, 1.49},
    {"academy35",    21.95, 16.00, 127.0, 1.50},
    {"super35",      24.89, 18.66, 127.0, 1.50},
    {"65mm",         52.48, 23.01, 127.0, 1.50},
    {"35mm",         36.00, 24.00, 125.0, 1.50},
    {"120",          56.00, 56.00, 100.0, 1.49},
    {"4x5",          120.0, 95.0,  190.0, 1.65},
    {"instaxmini",   62.00, 46.00, 100.0, 1.65},
    {"instaxsquare", 62.00, 62.00, 100.0, 1.65},
    {"instaxwide",   99.00, 62.00, 100.0, 1.65},
};

bool isAsciiDigit(char c) noexcept { return c >= '0' && c <= '9'; }

double inferStockIso(const std::string& stock_id, const std::string& display_name) {
    static const std::pair<const char*, double> known[] = {
        {"aerocolor2460", 125.0}, {"aerochrome1443", 400.0}, {"doublex5222", 250.0},
        {"hie", 80.0}, {"infraredcolor", 400.0}, {"instaxmini", 800.0}, {"instaxwide", 800.0},
        {"lomochromemetropolis", 200.0}, {"lomochromepurple", 400.0}, {"lomochrometurquoise", 200.0},
    };
    for (const auto& k : known) if (stock_id == k.first) return k.second;

    static const char* const speeds[] = {"25", "50", "64", "80", "100", "125", "160", "200",
                                         "250", "400", "500", "800", "1600", "3200"};
    for (const std::string* src : {&stock_id, &display_name}) {
        const std::string& s = *src;
        // Last speed number that stands alone (no digit on either side).
        const char* last = nullptr;
        size_t i = 0;
        while (i < s.size()) {
            bool matched = false;
            if (i == 0 || !isAsciiDigit(s[i - 1])) {
                for (const char* alt : speeds) {
                    const size_t n = std::strlen(alt);
                    if (s.compare(i, n, alt) == 0 && !(i + n < s.size() && isAsciiDigit(s[i + n]))) {
                        last = alt;
                        i += n;
                        matched = true;
                        break;
                    }
                }
            }
            if (!matched) ++i;
        }
        if (last) return std::atof(last);
        // Else the first speed number found anywhere, even inside a longer number.
        for (i = 0; i < s.size(); ++i) {
            for (const char* alt : speeds) {
                if (s.compare(i, std::strlen(alt), alt) == 0) return std::atof(alt);
            }
        }
    }
    return 400.0;
}

// ---------------------------------------------------------------------------------------------
// Intermediate record: what the reference appends to its dye_sets / base_supports / ... lists
// ---------------------------------------------------------------------------------------------
struct CurveOut {
    LayerKind    layer = LayerKind::Red;
    DensityBasis basis = DensityBasis::AnalyticalNet;
    Spec         log_h;
    Spec         density;
};

struct DonorOut {
    std::string name;
    Spec        sensitivity;
    Spec        inhibition;
    double      release_kappa = 1.0;
    double      release_gamma = 1.0;
    CurveOut    curve;
};

struct ConditionOut {
    double                stops = 0.0;
    std::vector<CurveOut> curves;
    bool                  has_dir = false;       // dir_matrix_3x3 + kappa + gamma written
    Spec                  dir_matrix, dir_kappa, dir_gamma;
    bool                  has_adjacency = false; // adjacency_radius_mm written
    double                adjacency_radius_mm = 0.0;
    double                adjacency_strength = 0.0;
    std::vector<CurveOut> donor_curves;
    double                grain_strength_override = -1.0;
    double                grain_size_mm_override = -1.0;
    double                grain_fog_density_override = -1.0;
    Spec                  grain_layer_weights_override;
    double                adjacency_strength_override = -1.0;
};

struct GrainPhysics {
    int                  density_law = 0;
    double               fog_density = 0.03;
    Spec                 density_profile;
    double               reversal_exponent = 1.1;
    double               reversal_shoulder = 3.0;
    double               crystal_radius_span = 6.0;
    Spec                 crystal_sublayer_shares;
    double               crystal_coating_scale = 1.0;
    GranularityReadBasis read_basis = GranularityReadBasis::Auto;
};

struct StockOut {
    std::string id;
    std::string display_name;

    Polarity          polarity = Polarity::Negative;
    std::vector<Spec> unit_dyes;
    bool              has_silver = false;
    Spec              silver_spectrum;
    bool              has_mask_headroom = false;
    Spec              mask_headroom_d;
    Spec              callier_q;

    Spec   base_mask_spectrum;
    double thickness_um = 125.0;
    double refractive_index = 1.5;
    bool   has_backing_absorber = false;
    Spec   backing_absorber;
    bool   has_haze = false;
    double haze_sigma_mm = 0.0;

    Spec    emulsion_depths_um;
    Spec    mtf_sigma_mm;
    bool    has_mtf_two_scale = false; // written only where a layer has a second MTF scale
    Spec    mtf_secondary_sigma_mm;
    Spec    mtf_primary_share;
    bool    has_halo_shape = false;
    Spec    halo_components_mm;
    Spec    halo_weights;
    Spec    halo_strength_rgb;
    Spec    turb_near_sigma_mm;
    Spec    turb_wide_sigma_mm;
    Spec    turb_near_share;
    Spec    turb_strength_rgb;
    bool    has_halo_return_matrix = false;
    Spec    halo_return_matrix_3x3;
    uint8_t backing_kind = 0u;
    Spec    halo_stack_params;

    double                    iso = 100.0;
    double                    reference_kelvin = 5500.0;
    std::vector<Spec>         spectral_sensitivities;
    std::vector<ConditionOut> conditions;
    std::vector<DonorOut>     donor_layers;

    double       rms_at_d1 = 0.0;
    double       clump_radius_mm = 0.004;
    bool         has_mottle = false;
    double       mottle_share = 0.0;
    double       mottle_radius_ratio = 4.0;
    double       luma_corr_share = 0.6;
    Spec         layer_weights;
    GrainPhysics grain;

    double gauge_w = 36.0;
    double gauge_h = 24.0;
};

const Spec kDefaultGrainDensityProfile = {
    20.0, 0.3373, 0.2629, 0.8187, 1.1811, 0.3212,
    20.0, 0.3583, 0.3183, 1.6514, 1.4856, 0.3631,
    20.0, 0.1069, 0.5457, 4.2644, 1.3800, 0.3446,
};

double clampd(double v, double lo, double hi) noexcept { return pyMin(pyMax(v, lo), hi); }

// Family-matched two-scale fine emulsion MTF fallbacks (mirrors kUnfittedCatalogMtf in ffpack_import.py).
struct UnfittedCatalogMtf {
    const char* id;
    double m1[3];
    double m2[3];
    double share[3];
};

constexpr UnfittedCatalogMtf kUnfittedCatalogMtf[] = {
    {"gold200",              {0.0098, 0.0072, 0.0086},     {0.0036, 0.0025, 0.0027},     {0.60, 0.62, 0.45}},
    {"fuji200",              {0.0098, 0.0072, 0.0086},     {0.0036, 0.0025, 0.0027},     {0.60, 0.62, 0.45}},
    {"ultramax400",          {0.0110, 0.0082, 0.0095},     {0.0040, 0.0028, 0.0030},     {0.62, 0.64, 0.48}},
    {"fuji400",              {0.0110, 0.0082, 0.0095},     {0.0040, 0.0028, 0.0030},     {0.62, 0.64, 0.48}},
    {"kodacolor100",         {0.0084, 0.0064, 0.0076},     {0.0030, 0.0022, 0.0024},     {0.55, 0.58, 0.42}},
    {"lomocolor100",         {0.0084, 0.0064, 0.0076},     {0.0030, 0.0022, 0.0024},     {0.55, 0.58, 0.42}},
    {"cinestill400d",        {0.010079, 0.008876, 0.011221}, {0.003239, 0.002223, 0.002854}, {0.637524, 0.540802, 0.340064}},
    {"phoenix200",           {0.0135, 0.0110, 0.0115},     {0.0048, 0.0038, 0.0040},     {0.65, 0.65, 0.55}},
    {"lomochromemetropolis", {0.0095, 0.0075, 0.0085},     {0.0034, 0.0025, 0.0027},     {0.58, 0.60, 0.46}},
    {"lomochromepurple",     {0.0095, 0.0075, 0.0085},     {0.0034, 0.0025, 0.0027},     {0.58, 0.60, 0.46}},
    {"lomochrometurquoise",  {0.0095, 0.0075, 0.0085},     {0.0034, 0.0025, 0.0027},     {0.58, 0.60, 0.46}},
    {"aerocolor2460",        {0.0070, 0.0055, 0.0065},     {0.0022, 0.0018, 0.0020},     {0.55, 0.45, 0.40}},
    {"hp5plus400",           {0.0076, 0.0076, 0.0076},     {0.0028, 0.0028, 0.0028},     {0.52, 0.52, 0.52}},
    {"delta3200",            {0.0125, 0.0125, 0.0125},     {0.0045, 0.0045, 0.0045},     {0.62, 0.62, 0.62}},
    {"fp4plus125",           {0.0052, 0.0052, 0.0052},     {0.0020, 0.0020, 0.0020},     {0.48, 0.48, 0.48}},
    {"delta400",             {0.0062, 0.0062, 0.0062},     {0.0024, 0.0024, 0.0024},     {0.45, 0.45, 0.45}},
    {"panfplus50",           {0.0042, 0.0042, 0.0042},     {0.0017, 0.0017, 0.0017},     {0.40, 0.40, 0.40}},
    {"sfx200",               {0.0076, 0.0076, 0.0076},     {0.0028, 0.0028, 0.0028},     {0.52, 0.52, 0.52}},
    {"acros100",             {0.0042, 0.0042, 0.0042},     {0.0016, 0.0016, 0.0016},     {0.35, 0.35, 0.35}},
    {"agfachrome50",         {0.0105, 0.0105, 0.0105},     {0.0030, 0.0030, 0.0030},     {0.38, 0.38, 0.38}},
    {"agfachrome200",        {0.0145, 0.0145, 0.0145},     {0.0043, 0.0043, 0.0043},     {0.44, 0.44, 0.44}},
    {"kodachrome25",         {0.0065, 0.0055, 0.0048},     {0.0020, 0.0017, 0.0015},     {0.42, 0.42, 0.42}},
    {"kodachrome64",         {0.0078, 0.0066, 0.0056},     {0.0024, 0.0020, 0.0018},     {0.46, 0.46, 0.46}},
    {"kodachrome200",        {0.0110, 0.0092, 0.0078},     {0.0034, 0.0028, 0.0025},     {0.52, 0.52, 0.52}},
};

struct TurbidityFields {
    Spec near_sigma_mm;
    Spec wide_sigma_mm;
    Spec near_share;
    Spec strength_rgb;
};

TurbidityFields deriveEmulsionTurbidity(Ctx& ctx, const JsonValue& stock, double iso,
                                        bool is_mono, bool is_rev, bool is_refl) {
    TurbidityFields out;
    const size_t layers = is_mono ? 1u : 3u;
    if (const JsonValue* hp = member(stock, "halationProfile")) {
        if (!hp->isObject()) {
            ctx.fail("field 'halationProfile' must be an object");
            return out;
        }
        const Spec dshare = numberListOr(ctx, *hp, "diffuseShare", {}, "halationProfile.diffuseShare");
        const Spec dsigma = numberListOr(ctx, *hp, "diffuseSigmaMM", {}, "halationProfile.diffuseSigmaMM");
        if (!ctx.ok()) return out;
        if (!dshare.empty() && !dsigma.empty() && pyMaxOf(dshare) > 0.0 && pyMaxOf(dsigma) > 0.0) {
            out.near_sigma_mm.resize(layers);
            out.wide_sigma_mm.resize(layers);
            out.near_share.resize(layers, 0.65);
            out.strength_rgb.resize(layers);
            for (size_t i = 0; i < layers; ++i) {
                const double sn = clampd(i < dsigma.size() ? dsigma[i] : dsigma.back(), 0.0, 2.5);
                const double sw = clampd(sn * 2.75, 0.0, 5.0);
                const double wt = clampd(i < dshare.size() ? dshare[i] : dshare.back(), 0.0, 0.45);
                out.near_sigma_mm[i] = pyRound(sn, 6);
                out.wide_sigma_mm[i] = pyRound(sw, 6);
                out.near_share[i]    = pyRound(0.65, 6);
                out.strength_rgb[i]  = pyRound(wt, 6);
            }
            return out;
        }
    }

    // Grain morphology (tabular vs cubic angular exponent q) and physical coating thickness/depths
    double q0 = 2.0;
    double emUm = is_mono ? 10.0 : 18.0;
    bool hasRecDepths = false;
    double recDepthsUm[3] = {0.0, 0.0, 0.0};
    if (const JsonValue* lt = member(stock, "layeredTransport"); lt && lt->isObject()) {
        if (const JsonValue* ang = member(*lt, "angularExponent"); ang && ang->isArray() && !ang->array().empty()) {
            const JsonValue& a0 = ang->array()[0];
            if (a0.isNumber()) {
                q0 = pyMax(0.0, a0.number());
            } else if (a0.isArray() && !a0.array().empty()) {
                const JsonValue& elem = (54u < a0.array().size()) ? a0.array()[54u] : a0.array().back();
                if (elem.isNumber()) q0 = pyMax(0.0, elem.number());
            }
        }
        if (const JsonValue* lyrs = member(*lt, "layers"); lyrs && lyrs->isArray() && !lyrs->array().empty() && lyrs->array()[0].isObject()) {
            const JsonValue* tv = member(lyrs->array()[0], "thicknessMM");
            const double t0 = (tv && tv->isNumber()) ? tv->number() : 0.0;
            if (t0 > 0.0 && t0 < 0.06) {
                emUm = clampd(t0 * 1000.0, 4.0, 60.0);
            }
        }
        if (const JsonValue* rd = member(*lt, "recordDepthMM"); rd && rd->isArray() && rd->array().size() >= 3u) {
            if (rd->array()[0].isNumber() && rd->array()[1].isNumber() && rd->array()[2].isNumber()) {
                const double d0 = rd->array()[0].number() * 1000.0;
                if (d0 > 1e-3) {
                    hasRecDepths = true;
                    for (size_t c = 0; c < 3u; ++c) recDepthsUm[c] = pyMax(0.5, rd->array()[c].number() * 1000.0);
                }
            }
        }
    }
    const double morph = clampd(1.0 - 0.14 * clampd((q0 - 2.0) / 2.0, -0.35, 1.0), 0.84, 1.05);
    const double thickScale = clampd(emUm / (is_mono ? 10.0 : 18.0), 0.75, 1.25);

    const double speedT    = clampd(std::log2(pyMax(iso, 25.0) / 100.0), -1.5, 5.0);
    const double speedNorm = clampd((speedT + 1.0) / 4.0, 0.0, 1.35);
    Spec sn, sw, sh, wt;
    if (is_refl) {
        sn = {0.032, 0.026, 0.022};
        sw = {0.085, 0.070, 0.058};
        sh = {0.62, 0.62, 0.62};
        wt = {0.22, 0.17, 0.12};
    } else if (is_mono) {
        const double w = clampd((0.11 + 0.09 * speedNorm) * morph, 0.0, 0.45);
        sn = {(0.016 + 0.008 * speedNorm) * thickScale};
        sw = {(0.044 + 0.024 * speedNorm) * thickScale};
        sh = {0.62};
        wt = {w};
    } else {
        const double revW  = is_rev ? 0.72 : 1.0;
        const double revSn = is_rev ? 0.90 : 1.0;
        const double revSw = is_rev ? 0.88 : 1.0;
        const double wR    = (0.14 + 0.11 * speedNorm) * revW * morph;
        const double snR   = (0.017 + 0.007 * speedNorm) * revSn * thickScale;
        const double swR   = (0.048 + 0.020 * speedNorm) * revSw * thickScale;
        double wRatios[3] = {1.0, 0.70, 0.48};
        double sRatios[3] = {1.0, 0.78, 0.58};
        if (hasRecDepths) {
            for (size_t c = 1; c < 3u; ++c) {
                const double dr = clampd(recDepthsUm[c] / recDepthsUm[0], 0.15, 1.0);
                sRatios[c] = 0.5 * sRatios[c] + 0.5 * libmPow(dr, 0.45);
                wRatios[c] = 0.5 * wRatios[c] + 0.5 * libmPow(dr, 0.55);
            }
        }
        sn.resize(3); sw.resize(3); sh = {0.62, 0.62, 0.62}; wt.resize(3);
        for (size_t c = 0; c < 3; ++c) {
            sn[c] = snR * sRatios[c];
            sw[c] = swR * sRatios[c];
            wt[c] = clampd(wR * wRatios[c], 0.0, 0.45);
        }
    }
    for (double& v : sn) v = pyRound(v, 6);
    for (double& v : sw) v = pyRound(v, 6);
    for (double& v : sh) v = pyRound(v, 6);
    for (double& v : wt) v = pyRound(v, 6);
    out.near_sigma_mm = std::move(sn);
    out.wide_sigma_mm = std::move(sw);
    out.near_share    = std::move(sh);
    out.strength_rgb  = std::move(wt);
    return out;
}

struct HaloStackMeta {
    double  thickness_um         = 125.0;
    double  refractive_index     = 1.5;
    Spec    emulsion_depths_um;
    uint8_t backing_kind         = 0u;
    Spec    halo_stack_params;
    bool    has_backing_absorber = false;
    Spec    backing_absorber;
};

// Mirrors extract_halo_stack_meta in ffpack_import.py operation-for-operation.
HaloStackMeta extractHaloStackMeta(const JsonValue& stock, bool is_mono, bool is_rev, bool is_refl,
                                   const Spec& base_spec, const Spec& hal_strength,
                                   double default_thickness_um, double default_n,
                                   const std::array<double, 3>& default_depths_um) {
    auto sampleBand = [](const JsonValue* v, size_t band, double def) -> double {
        if (!v || v->isNull()) return def;
        if (v->isNumber()) return v->number();
        if (v->isArray() && !v->array().empty()) {
            const auto& a = v->array();
            const JsonValue& elem = (band < a.size()) ? a[band] : a.back();
            if (elem.isNumber()) return elem.number();
        }
        return def;
    };

    double thicknessUm     = default_thickness_um;
    double refractiveIndex = default_n;
    double emUm            = is_mono ? 10.0 : 18.0;
    double depthsUm[3]     = {
        is_mono ? 8.0 : default_depths_um[0],
        is_mono ? 8.0 : default_depths_um[1],
        is_mono ? 8.0 : default_depths_um[2],
    };
    double q[3]            = {2.01, 2.01, 2.01};
    double capP            = 0.5;
    Spec ahOd81(static_cast<size_t>(kBands), 0.0);
    double baseBulkOd      = 0.005;
    bool hasFixedRear      = false;
    double fixedRearRefl   = 0.0;
    bool hasLt             = false;
    bool hasPreAbs         = false;
    bool hasPostAbs        = false;
    double maxBulkOd       = 0.0;

    if (const JsonValue* lt = member(stock, "layeredTransport"); lt && lt->isObject()) {
        if (const JsonValue* layersRaw = member(*lt, "layers"); layersRaw && layersRaw->isArray() && !layersRaw->array().empty()) {
            hasLt = true;
            const auto& layers = layersRaw->array();
            if (const JsonValue* rd = member(*lt, "recordDepthMM"); rd && rd->isArray() && !rd->array().empty()) {
                if (is_mono && rd->array()[0].isNumber()) {
                    const double d0 = pyMax(1.0, rd->array()[0].number() * 1000.0);
                    depthsUm[0] = depthsUm[1] = depthsUm[2] = d0;
                } else if (!is_mono && rd->array().size() >= 3u) {
                    for (size_t c = 0; c < 3u; ++c) {
                        if (rd->array()[c].isNumber()) depthsUm[c] = pyMax(1.0, rd->array()[c].number() * 1000.0);
                    }
                }
            }
            if (const JsonValue* ang = member(*lt, "angularExponent"); ang && ang->isArray() && !ang->array().empty()) {
                for (size_t c = 0; c < 3u; ++c) {
                    const JsonValue& src = (c < ang->array().size()) ? ang->array()[c] : ang->array()[0];
                    q[c] = clampd(sampleBand(&src, 54u, 2.01), 0.5, 6.0);
                }
            }
            if (const JsonValue* cap = member(*lt, "captureProbability"); cap && cap->isArray() && !cap->array().empty()) {
                capP = clampd(sampleBand(&cap->array()[0], 54u, 0.5), 0.05, 1.0);
            }
            if (const JsonValue* rr = member(*lt, "rearReflectance"); rr && !rr->isNull()) {
                hasFixedRear  = true;
                fixedRearRefl = clampd(sampleBand(rr, 54u, 0.0), 0.0, 1.0);
            }

            int supportIdx = -1;
            for (size_t idx = 0; idx < layers.size(); ++idx) {
                if (layers[idx].isObject()) {
                    const JsonValue* lid = member(layers[idx], "id");
                    if (lid && lid->isString() && lid->string() == "support") {
                        supportIdx = static_cast<int>(idx);
                        break;
                    }
                }
            }
            if (supportIdx < 0) {
                double bestT = 0.05;
                for (size_t idx = 0; idx < layers.size(); ++idx) {
                    if (layers[idx].isObject()) {
                        const JsonValue* tv = member(layers[idx], "thicknessMM");
                        const double tMm = (tv && tv->isNumber()) ? tv->number() : 0.0;
                        if (tMm >= bestT) {
                            bestT = tMm;
                            supportIdx = static_cast<int>(idx);
                        }
                    }
                }
            }

            if (layers[0].isObject() && supportIdx != 0) {
                const JsonValue* tv = member(layers[0], "thicknessMM");
                const double t0 = (tv && tv->isNumber()) ? tv->number() : 0.0;
                if (t0 > 0.0) emUm = clampd(t0 * 1000.0, 4.0, 60.0);
            }

            if (supportIdx >= 0 && layers[static_cast<size_t>(supportIdx)].isObject()) {
                const JsonValue& sup = layers[static_cast<size_t>(supportIdx)];
                const JsonValue* stv = member(sup, "thicknessMM");
                const double stMm = pyMax(0.02, (stv && stv->isNumber()) ? stv->number() : (thicknessUm * 1e-3));
                thicknessUm     = pyRound(stMm * 1000.0, 4);
                refractiveIndex = pyRound(clampd(sampleBand(member(sup, "refractiveIndex"), 42u, default_n), 1.35, 1.85), 5);
                const double supOd = clampd(sampleBand(member(sup, "absorptionPerMM"), 54u, 0.0) * stMm / kLn10, 0.0, 2.0);
                maxBulkOd = pyMax(maxBulkOd, supOd);
                if (supOd > 0.005) baseBulkOd = supOd;
            }

            for (size_t idx = 0; idx < layers.size(); ++idx) {
                if (static_cast<int>(idx) == supportIdx || !layers[idx].isObject()) continue;
                const JsonValue& ly = layers[idx];
                const JsonValue* tv = member(ly, "thicknessMM");
                const double tMm = (tv && tv->isNumber()) ? pyMax(0.0, tv->number()) : 0.0;
                if (tMm <= 0.0) continue;
                const JsonValue* ab = member(ly, "absorptionPerMM");
                double lMax = 0.0;
                Spec lOd(static_cast<size_t>(kBands), 0.0);
                for (size_t w = 0; w < static_cast<size_t>(kBands); ++w) {
                    const double v = pyMax(0.0, sampleBand(ab, w, 0.0)) * tMm / kLn10;
                    lOd[w] = v;
                    if (v > lMax) lMax = v;
                }
                if (lMax > 1e-5) {
                    for (size_t w = 0; w < static_cast<size_t>(kBands); ++w) ahOd81[w] += lOd[w];
                    if (supportIdx >= 0 && static_cast<int>(idx) < supportIdx) hasPreAbs = true;
                    else if (supportIdx >= 0 && static_cast<int>(idx) > supportIdx) hasPostAbs = true;
                }
            }
        }
    }

    double maxAhOd = pyMaxOf(ahOd81);
    const double od450 = ahOd81[14u];
    const double od650 = ahOd81[54u];
    const bool isFlatCarbon = (od650 >= 0.85) && (std::fabs(od450 - od650) <= 0.02 * pyMax(od450, 1e-6));

    uint8_t backingKind = 1u;
    if (is_refl) {
        backingKind = 1u;
    } else if (hasLt && maxAhOd <= 1e-5 && maxBulkOd <= 0.02 && !hasFixedRear) {
        backingKind = 4u;
    } else if (is_mono) {
        backingKind = 3u;
        if (maxBulkOd <= 0.02) {
            baseBulkOd = (od650 > 0.05) ? clampd(0.50 * od650, 0.24, 0.38) : 0.28;
        }
        std::fill(ahOd81.begin(), ahOd81.end(), 0.0);
        maxAhOd = 0.0;
    } else if (hasPreAbs && hasPostAbs) {
        backingKind = 5u;
    } else if (hasPostAbs || (isFlatCarbon && hal_strength[0] <= 0.0015)) {
        backingKind = 2u;
    } else if (hasLt) {
        backingKind = 1u;
    } else {
        if (hal_strength[0] >= 0.12) backingKind = 4u;
        else if (hal_strength[0] > 0.0 && hal_strength[0] <= 0.0015) backingKind = 2u;
        else backingKind = 1u;
    }

    const bool hasBackingAbs = (maxAhOd > 1e-5);
    if (hasBackingAbs) {
        for (double& v : ahOd81) v = pyRound(clampd(v, 0.0, 5.95), 6);
    }
    for (size_t c = 0; c < 3u; ++c) {
        depthsUm[c] = pyRound(clampd(depthsUm[c], 1.0, emUm * 0.95), 4);
    }

    int flags = 0;
    if (!is_mono && !is_rev && (base_spec[14u] - base_spec[54u] > 0.15)) flags |= 1;
    if (!is_mono && !is_refl) flags |= 2;
    if (q[0] >= 3.0) flags |= 4;
    if (is_refl) flags |= 8;
    if (hasFixedRear) flags |= 16;

    HaloStackMeta m;
    m.thickness_um         = thicknessUm;
    m.refractive_index     = refractiveIndex;
    m.emulsion_depths_um   = is_mono ? Spec{depthsUm[0]} : Spec{depthsUm[0], depthsUm[1], depthsUm[2]};
    m.backing_kind         = backingKind;
    m.has_backing_absorber = hasBackingAbs;
    m.backing_absorber     = std::move(ahOd81);
    m.halo_stack_params    = {
        pyRound(emUm, 6),
        pyRound(depthsUm[0], 6), pyRound(depthsUm[1], 6), pyRound(depthsUm[2], 6),
        pyRound(q[0], 6), pyRound(q[1], 6), pyRound(q[2], 6),
        pyRound(capP, 6),
        pyRound(m.backing_absorber[54u], 6), pyRound(m.backing_absorber[34u], 6), pyRound(m.backing_absorber[14u], 6),
        pyRound(baseBulkOd, 6),
        static_cast<double>(flags),
        pyRound(fixedRearRefl, 6),
    };
    return m;
}

bool extractHaloReturnMatrix(Ctx& ctx, const JsonValue& stock, bool is_mono, Spec& out_flat) {
    if (is_mono) return false;
    const JsonValue* mat = member(stock, "halationReturnMatrix");
    if (!mat) return false;
    if (!mat->isArray() || mat->array().size() != 3) {
        ctx.fail("field 'halationReturnMatrix' must be a 3 x 3 array of numbers");
        return false;
    }
    Spec flat;
    flat.reserve(9);
    for (size_t r = 0; r < 3; ++r) {
        const Spec row = requireNumberList(ctx, &mat->array()[r], "halationReturnMatrix[" + std::to_string(r) + "]");
        if (!ctx.ok()) return false;
        if (row.size() != 3) {
            ctx.fail("field 'halationReturnMatrix[" + std::to_string(r) + "]' must hold 3 entries");
            return false;
        }
        double vals[3];
        PySum s;
        for (size_t c = 0; c < 3; ++c) {
            vals[c] = pyMax(0.0, row[c]);
            s.add(vals[c]);
        }
        const double rowSum = s.value();
        if (rowSum > 1e-12) {
            for (size_t c = 0; c < 3; ++c) flat.push_back(pyRound(vals[c] / rowSum, 6));
        } else {
            for (size_t c = 0; c < 3; ++c) flat.push_back((c == r) ? 1.0 : 0.0);
        }
    }
    out_flat = std::move(flat);
    return true;
}

struct DerivedBaseHalation {
    bool valid = false;
    Spec components_mm;
    Spec weights;
    Spec strength_rgb;
};

// Mirrors derive_base_halation in ffpack_import.py: deterministic 650 nm multi-bounce Fresnel+TIR
// slab solve over layeredTransport, fitted as 1-Gaussian (or 2-Gaussian for unbacked clear supports).
DerivedBaseHalation deriveBaseHalation(Ctx& ctx, const JsonValue& stock, bool is_mono,
                                       double hal_look_scale, const Spec& hal_strength) {
    DerivedBaseHalation out;
    const JsonValue* lt = member(stock, "layeredTransport");
    if (!lt || lt->isNull()) return out;
    if (!lt->isObject()) {
        ctx.fail("field 'layeredTransport' must be an object");
        return out;
    }
    const JsonValue* layersRaw = member(*lt, "layers");
    if (!layersRaw || !layersRaw->isArray() || layersRaw->array().empty()) return out;

    constexpr size_t kBand = 54u; // 650 nm (380 + 54 * 5 nm)
    auto sampleCurve = [&](const JsonValue* v, double def) -> double {
        if (!v || v->isNull()) return def;
        if (v->isNumber()) return v->number();
        if (v->isArray() && !v->array().empty()) {
            const auto& a = v->array();
            const JsonValue& elem = (kBand < a.size()) ? a[kBand] : a.back();
            if (elem.isNumber()) return elem.number();
        }
        return def;
    };

    double depthEm = 0.015;
    if (const JsonValue* rd = member(*lt, "recordDepthMM"); rd && rd->isArray() && !rd->array().empty() && rd->array()[0].isNumber()) {
        depthEm = pyMax(0.0, rd->array()[0].number());
    }
    double q = 1.0;
    if (const JsonValue* aa = member(*lt, "angularExponent"); aa && aa->isArray() && !aa->array().empty()) {
        q = pyMax(0.0, sampleCurve(&aa->array()[0], 1.0));
    }
    double capP = 0.5;
    if (const JsonValue* ca = member(*lt, "captureProbability"); ca && ca->isArray() && !ca->array().empty()) {
        capP = clampd(sampleCurve(&ca->array()[0], 0.5), 0.01, 1.0);
    }
    const double nFront = pyMax(1.0, sampleCurve(member(*lt, "frontIndex"), 1.0));
    const double nRear  = pyMax(1.0, sampleCurve(member(*lt, "rearIndex"), 1.0));
    const JsonValue* rearRefl = member(*lt, "rearReflectance");
    const bool hasRearRefl = (rearRefl != nullptr && !rearRefl->isNull());
    const double rRearFixed = hasRearRefl ? clampd(sampleCurve(rearRefl, 0.0), 0.0, 1.0) : 0.0;

    struct SlabLayer { double t; double n; double a; };
    std::vector<SlabLayer> layers;
    layers.reserve(layersRaw->array().size());
    double maxAbs = 0.0;
    double totalT = 0.0;
    for (const JsonValue& ly : layersRaw->array()) {
        if (!ly.isObject()) continue;
        const JsonValue* tv = member(ly, "thicknessMM");
        const double t = (tv && tv->isNumber()) ? pyMax(0.0, tv->number()) : 0.0;
        const double ni = pyMax(1.0, sampleCurve(member(ly, "refractiveIndex"), 1.5));
        const JsonValue* abRaw = member(ly, "absorptionPerMM");
        const double ai = pyMax(0.0, sampleCurve(abRaw, 0.0));
        if (abRaw && abRaw->isArray() && !abRaw->array().empty()) {
            for (const JsonValue& av : abRaw->array()) {
                if (av.isNumber() && av.number() > maxAbs) maxAbs = av.number();
            }
        } else if (ai > maxAbs) {
            maxAbs = ai;
        }
        totalT += t;
        layers.push_back({t, ni, ai});
    }
    if (layers.empty() || totalT <= 1e-6) return out;

    Spec effStrength = {hal_strength[0], hal_strength[1], hal_strength[2]};
    const bool unbacked = (maxAbs <= 0.0) && !hasRearRefl;
    if (unbacked && effStrength[0] > 0.0) {
        if (const JsonValue* rtd = member(*lt, "returnedToDirect"); rtd && rtd->isArray() && rtd->array().size() >= 3u) {
            Spec rtdMeans(3, 0.0);
            bool validRtd = true;
            for (size_t c = 0; c < 3u; ++c) {
                const JsonValue& ch = rtd->array()[c];
                if (ch.isArray() && !ch.array().empty()) {
                    PySum sumC;
                    for (const JsonValue& v : ch.array()) {
                        if (!v.isNumber()) { validRtd = false; break; }
                        sumC.add(v.number());
                    }
                    if (!validRtd) break;
                    rtdMeans[c] = pyMax(0.0, (sumC.value() / static_cast<double>(ch.array().size())) * hal_look_scale);
                } else if (ch.isNumber()) {
                    rtdMeans[c] = pyMax(0.0, ch.number() * hal_look_scale);
                } else {
                    validRtd = false;
                    break;
                }
            }
            if (validRtd && rtdMeans[0] > effStrength[0]) {
                effStrength = std::move(rtdMeans);
            }
        }
    }

    double nRec = layers[0].n;
    double accT = 0.0;
    for (const SlabLayer& ly : layers) {
        if (depthEm <= accT + ly.t) { nRec = ly.n; break; }
        accT += ly.t;
    }

    auto fresnelSP = [](double n1, double n2, double p, double& rs, double& rp) noexcept {
        if (p >= n1 || p >= n2) { rs = 1.0; rp = 1.0; return; }
        const double r1 = p / n1, r2 = p / n2;
        const double c1 = std::sqrt(pyMax(0.0, 1.0 - r1 * r1));
        const double c2 = std::sqrt(pyMax(0.0, 1.0 - r2 * r2));
        const double ds = n1 * c1 + n2 * c2;
        const double dp = n2 * c1 + n1 * c2;
        const double qs = (ds > 0.0) ? ((n1 * c1 - n2 * c2) / ds) : 1.0;
        const double qp = (dp > 0.0) ? ((n2 * c1 - n1 * c2) / dp) : 1.0;
        rs = qs * qs;
        rp = qp * qp;
    };

    constexpr int kAngles = 96;
    constexpr int kMaxBounces = 10;
    struct Sample { double r; double w; };
    std::vector<Sample> samples;
    samples.reserve(static_cast<size_t>(kAngles) * 4u);
    const double nTop = layers.front().n;
    const double nBot = layers.back().n;
    const double invQ1 = 1.0 / (q + 1.0);
    for (int i = 0; i < kAngles; ++i) {
        const double u = libmPow((static_cast<double>(i) + 0.5) / static_cast<double>(kAngles), invQ1);
        const double p = nRec * std::sqrt(pyMax(0.0, 1.0 - u * u));
        const double w0 = 0.5 / static_cast<double>(kAngles);

        double drDown = 0.0, drUp = 0.0;
        double attDown = 1.0, attUp = 1.0;
        double acc = 0.0;
        bool blocked = false;
        for (const SlabLayer& ly : layers) {
            if (p >= ly.n * (1.0 - 1e-9)) { blocked = true; break; }
            const double sinJ = p / ly.n;
            const double cosJ = std::sqrt(pyMax(1e-12, 1.0 - sinJ * sinJ));
            const double tanJ = sinJ / cosJ;
            const double z0 = acc;
            const double z1 = acc + ly.t;
            if (z1 > depthEm) {
                const double tb = pyMin(ly.t, z1 - depthEm);
                drDown += tb * tanJ;
                if (ly.a > 0.0) attDown *= std::exp(-ly.a * tb / cosJ);
            }
            if (z0 < depthEm) {
                const double ta = pyMin(ly.t, depthEm - z0);
                drUp += ta * tanJ;
                if (ly.a > 0.0) attUp *= std::exp(-ly.a * ta / cosJ);
            }
            acc = z1;
        }
        if (blocked) continue;

        double rrS = rRearFixed, rrP = rRearFixed;
        if (!hasRearRefl) fresnelSP(nBot, nRear, p, rrS, rrP);
        double rfS = 0.0, rfP = 0.0;
        fresnelSP(nTop, nFront, p, rfS, rfP);
        if (rrS + rrP <= 1e-12) continue;

        double sPow = w0 * attDown * rrS * attDown;
        double pPow = w0 * attDown * rrP * attDown;
        double rCur = 2.0 * drDown;
        for (int b = 0; b < kMaxBounces; ++b) {
            double tot = sPow + pPow;
            if (tot <= 1e-12) break;
            samples.push_back({rCur, tot * capP});
            sPow *= (1.0 - capP);
            pPow *= (1.0 - capP);
            sPow *= attUp * rfS * attUp;
            pPow *= attUp * rfP * attUp;
            rCur += 2.0 * drUp;
            tot = sPow + pPow;
            if (tot <= 1e-12) break;
            samples.push_back({rCur, tot * capP});
            sPow *= (1.0 - capP);
            pPow *= (1.0 - capP);
            sPow *= attDown * rrS * attDown;
            pPow *= attDown * rrP * attDown;
            rCur += 2.0 * drDown;
        }
    }

    PySum totWSum;
    for (const Sample& s : samples) totWSum.add(s.w);
    const double totW = totWSum.value();
    if (totW <= 1e-12) return out;
    for (Sample& s : samples) s.w /= totW;

    double xs[24];
    double yTrue[24];
    constexpr double kEps = 5e-4;
    const double invSqrt2 = 1.0 / std::sqrt(2.0);
    const double twoOverPi = 2.0 / 3.14159265358979323846;
    for (int k = 0; k < 24; ++k) {
        xs[k] = 0.04 * libmPow(50.0, static_cast<double>(k) / 23.0);
        double esf = 0.0;
        for (const Sample& s : samples) {
            if (s.r > xs[k]) esf += s.w * twoOverPi * std::acos(xs[k] / s.r);
        }
        yTrue[k] = std::log10(esf + kEps);
    }

    double best1Rmse = 1e9;
    double best1S = 0.14;
    for (int i = 0; i < 146; ++i) {
        const double s1 = pyRound(0.05 + 0.01 * static_cast<double>(i), 4);
        const double inv = invSqrt2 / s1;
        double err = 0.0;
        for (int k = 0; k < 24; ++k) {
            const double d = std::log10(std::erfc(xs[k] * inv) + kEps) - yTrue[k];
            err += d * d;
        }
        const double rmse = std::sqrt(err / 24.0);
        if (rmse < best1Rmse) { best1Rmse = rmse; best1S = s1; }
    }

    bool useTwo = false;
    double best2S1 = best1S, best2S2 = best1S, best2W1 = 1.0;
    if (!is_mono && best1Rmse > 0.12) {
        double s1Grid[27], s2Grid[26], w1Grid[18];
        double tS1[27][24], tS2[26][24];
        for (int i = 0; i < 27; ++i) {
            s1Grid[i] = pyRound(0.08 + 0.02 * static_cast<double>(i), 4);
            const double inv = invSqrt2 / s1Grid[i];
            for (int k = 0; k < 24; ++k) tS1[i][k] = std::erfc(xs[k] * inv);
        }
        for (int i = 0; i < 26; ++i) {
            s2Grid[i] = pyRound(0.25 + 0.05 * static_cast<double>(i), 4);
            const double inv = invSqrt2 / s2Grid[i];
            for (int k = 0; k < 24; ++k) tS2[i][k] = std::erfc(xs[k] * inv);
        }
        for (int i = 0; i < 18; ++i) {
            w1Grid[i] = pyRound(0.10 + 0.05 * static_cast<double>(i), 4);
        }
        double best2Rmse = 1e9;
        for (int i1 = 0; i1 < 27; ++i1) {
            for (int i2 = 0; i2 < 26; ++i2) {
                if (s2Grid[i2] < s1Grid[i1] * 1.6) continue;
                for (int iw = 0; iw < 18; ++iw) {
                    const double w1 = w1Grid[iw];
                    const double w2 = 1.0 - w1;
                    double err = 0.0;
                    for (int k = 0; k < 24; ++k) {
                        const double d = std::log10(w1 * tS1[i1][k] + w2 * tS2[i2][k] + kEps) - yTrue[k];
                        err += d * d;
                    }
                    const double rmse = std::sqrt(err / 24.0);
                    if (rmse < best2Rmse) {
                        best2Rmse = rmse;
                        best2S1 = s1Grid[i1];
                        best2S2 = s2Grid[i2];
                        best2W1 = w1;
                    }
                }
            }
        }
        if ((best1Rmse - best2Rmse) > 0.04 && (1.0 - best2W1) >= 0.05) {
            useTwo = true;
        }
    }

    const double hw = pyMin(effStrength[0], 1.0);
    if (useTwo) {
        out.components_mm = {pyRound(best2S1, 4), pyRound(best2S2, 4)};
        out.weights       = {pyRound(hw * best2W1, 6), pyRound(hw * (1.0 - best2W1), 6)};
    } else {
        out.components_mm = {pyRound(best1S, 4)};
        out.weights       = {pyRound(hw, 6)};
    }
    out.strength_rgb = std::move(effStrength);
    out.valid = true;
    return out;
}

GrainPhysics extractGrainPhysics(Ctx& ctx, const JsonValue& stock, int default_law, double default_fog) {
    GrainPhysics g;
    int law = default_law;
    if (const JsonValue* v = member(stock, "grainDensityLaw")) {
        const double raw = requireNumber(ctx, v, "grainDensityLaw");
        // int(): truncation toward zero; out-of-range values are then clamped like any other.
        law = (raw >= 3.0) ? 3 : ((raw <= 0.0) ? 0 : static_cast<int>(raw));
    }
    g.density_law = std::min(std::max(law, 0), 3);
    g.fog_density = pyRound(clampd(numberIfPresent(ctx, stock, "grainFogDensity", default_fog, "grainFogDensity"), 0.0, 1.0), 6);

    Spec flat = kDefaultGrainDensityProfile;
    const JsonValue* prof = member(stock, "grainDensityProfile");
    if (prof && prof->isArray() && !prof->array().empty()) {
        const auto& arr = prof->array();
        auto padRow = [](Spec r) {
            if (r.size() == 3) { r.push_back(0.0); r.push_back(1.3); r.push_back(0.35); }
            return r;
        };
        if (arr[0].isArray() && arr.size() == 3) {
            Spec collected;
            for (size_t i = 0; i < 3 && ctx.ok(); ++i) {
                Spec r = padRow(requireNumberList(ctx, &arr[i], "grainDensityProfile[" + std::to_string(i) + "]"));
                if (r.size() == 6) collected.insert(collected.end(), r.begin(), r.end());
            }
            if (collected.size() == 18) flat = collected;
        } else {
            bool allNumbers = true;
            for (const JsonValue& e : arr) allNumbers = allNumbers && e.isNumber();
            if (allNumbers) {
                Spec r = padRow(requireNumberList(ctx, prof, "grainDensityProfile"));
                if (r.size() == 6) {
                    flat.clear();
                    for (int rep = 0; rep < 3; ++rep) flat.insert(flat.end(), r.begin(), r.end());
                }
            }
        }
    }
    for (double& v : flat) v = pyRound(v, 6);
    g.density_profile = flat;

    double revExp = 1.1, revSh = 3.0;
    const JsonValue* rev = member(stock, "grainReversalProfile");
    if (rev && rev->isArray() && rev->array().size() == 2) {
        const Spec r = requireNumberList(ctx, rev, "grainReversalProfile");
        if (r.size() == 2) {
            revExp = clampd(r[0], 0.1, 2.5);
            revSh  = clampd(r[1], 0.1, 10.0);
        }
    }
    g.reversal_exponent = pyRound(revExp, 6);
    g.reversal_shoulder = pyRound(revSh, 6);

    static const JsonValue kEmptyObject;
    const JsonValue* popPtr = member(stock, "crystalGrainPopulation");
    if (popPtr && !popPtr->isObject()) {
        if (truthy(popPtr)) ctx.fail("field 'crystalGrainPopulation' must be an object");
        popPtr = nullptr;
    }
    const JsonValue& pop = popPtr ? *popPtr : kEmptyObject;
    g.crystal_radius_span = pyRound(clampd(numberIfPresent(ctx, pop, "radiusSpan", 6.0, "crystalGrainPopulation.radiusSpan"), 1.0, 20.0), 6);
    Spec shares = {0.25, 0.25, 0.25, 0.25};
    const JsonValue* sharesRaw = member(pop, "sublayerShares");
    if (sharesRaw && sharesRaw->isArray() && sharesRaw->array().size() == 4) {
        const Spec raw = requireNumberList(ctx, sharesRaw, "crystalGrainPopulation.sublayerShares");
        if (raw.size() == 4 && raw[0] > 0.0 && raw[1] > 0.0 && raw[2] > 0.0 && raw[3] > 0.0) {
            PySum tot;
            for (double x : raw) tot.add(x);
            const double sTot = tot.value();
            for (size_t i = 0; i < 4; ++i) shares[i] = raw[i] / sTot;
        }
    }
    for (double& v : shares) v = pyRound(v, 6);
    g.crystal_sublayer_shares = shares;
    g.crystal_coating_scale = pyRound(clampd(numberIfPresent(ctx, pop, "coatingDensityScale", 1.0, "crystalGrainPopulation.coatingDensityScale"), 0.25, 4.0), 6);
    g.read_basis = GranularityReadBasis::Auto;
    if (const JsonValue* rb = member(stock, "granularityReadDensity")) {
        if (!rb->isString()) {
            ctx.fail("field 'granularityReadDensity' must be a string ('net' or 'gross')");
        } else if (rb->string() == "net") {
            g.read_basis = GranularityReadBasis::Net;
        } else if (rb->string() == "gross") {
            g.read_basis = GranularityReadBasis::Gross;
        } else {
            ctx.fail("field 'granularityReadDensity' must be 'net' or 'gross'");
        }
    }
    return g;
}

// (layer sensitivities, image dyes, minimum density or empty) -- reference: resolve_stock_spectral.
struct StockSpectral {
    Spec3 sens;
    Spec3 dyes;
    bool  has_base = false;
    Spec  base;
};

std::string requireString(Ctx& ctx, const JsonValue* v, const std::string& path) {
    if (!v) { ctx.fail("missing required field '" + path + "'"); return {}; }
    if (!v->isString()) { ctx.fail("field '" + path + "' must be a string"); return {}; }
    return v->string();
}

StockSpectral resolveStockSpectral(Ctx& ctx, const JsonValue& stock, const std::string& source_id, std::string& out_kind) {
    StockSpectral out;
    const JsonValue* spPtr = member(stock, "spectral");
    if (!spPtr || !spPtr->isObject()) {
        ctx.fail(spPtr ? "field 'spectral' must be an object" : "missing required field 'spectral'");
        return out;
    }
    const JsonValue& sp = *spPtr;
    const std::string kind = requireString(ctx, member(sp, "kind"), "spectral.kind");
    if (!ctx.ok()) return out;
    out_kind = kind;

    auto clampNonNegative = [](Spec3& s) {
        for (Spec& ch : s) for (double& v : ch) v = pyMax(0.0, v);
    };

    if (kind == "separatedBase") {
        out.sens = requireSpectra3(ctx, sp, "layerSensitivity", "spectral.layerSensitivity");
        clampNonNegative(out.sens);
        out.dyes = requireSpectra3(ctx, sp, "imageDyeDensity", "spectral.imageDyeDensity");
        out.base = requireSpectrum(ctx, member(sp, "minimumDensity"), "spectral.minimumDensity");
        out.has_base = true;
    } else if (kind == "samples") {
        out.sens = requireSpectra3(ctx, sp, "layerSensitivity", "spectral.layerSensitivity");
        clampNonNegative(out.sens);
        out.dyes = requireSpectra3(ctx, sp, "imageDyeDensity", "spectral.imageDyeDensity");
    } else if (kind == "measured") {
        Spec3 raw = requireSpectra3(ctx, sp, "layerSensitivity", "spectral.layerSensitivity");
        if (!ctx.ok()) return out;
        clampNonNegative(raw);
        if (source_id == "hp5plus400") {
            out.sens = raw; // The reference keeps this one stock's published trace untouched.
        } else {
            for (size_t c = 0; c < 3; ++c) out.sens[c] = normalizeSensitivityD65(continuedTails81(raw[c]));
        }
        out.dyes = familyDyes81(ctx, requireString(ctx, member(sp, "dyeFamily"), "spectral.dyeFamily"));
    } else if (kind == "color") {
        const Spec peaks = requireNumberList(ctx, member(sp, "peaksNM"), "spectral.peaksNM");
        const Spec widths = numberListOr(ctx, sp, "widthsNM", {58.0, 46.0, 42.0}, "spectral.widthsNM");
        if (!ctx.ok()) return out;
        if (peaks.size() < 3 || widths.size() < 3) {
            ctx.fail("fields 'spectral.peaksNM' and 'spectral.widthsNM' must each hold 3 entries");
            return out;
        }
        for (size_t layer = 0; layer < 3; ++layer) {
            const double lsig = widths[layer] * ((layer == 0) ? 0.54 : 0.62);
            const double rsig = widths[layer] * ((layer == 0) ? 0.32 : ((layer == 2) ? 0.62 : 0.78));
            out.sens[layer] = normalizeSensitivityD65(asymmetricGaussian81(peaks[layer], lsig, rsig));
        }
        out.dyes = familyDyes81(ctx, requireString(ctx, member(sp, "dyeFamily"), "spectral.dyeFamily"));
    } else if (kind == "monochrome") {
        const Spec weights = requireNumberList(ctx, member(sp, "rgbWeights"), "spectral.rgbWeights");
        if (!ctx.ok()) return out;
        if (weights.size() < 3) {
            ctx.fail("field 'spectral.rgbWeights' must hold 3 entries");
            return out;
        }
        const double centers[3] = {610.0, 545.0, 445.0};
        const double widths[3]  = {68.0, 62.0, 58.0};
        Spec resp(kBands, 0.0);
        for (size_t c = 0; c < 3; ++c) {
            const Spec band = asymmetricGaussian81(centers[c], widths[c], widths[c]);
            for (size_t i = 0; i < static_cast<size_t>(kBands); ++i) resp[i] += weights[c] * band[i];
        }
        const Spec norm = normalizeSensitivityD65(resp);
        out.sens = {norm, norm, norm};
        out.dyes = familyDyes81(ctx, "monochrome");
    } else {
        ctx.fail("unknown spectral.kind '" + kind + "'; expected samples, separatedBase, measured, color or monochrome");
        return out;
    }
    if (!ctx.ok()) return out;

    const double sfloor = numberOr(ctx, stock, "sensitivityFloor", 0.0, "sensitivityFloor");
    if (sfloor > 0.0) {
        for (Spec& ch : out.sens) {
            const double fl = sfloor * pyMaxOf(ch);
            for (double& v : ch) v = pyMax(v, fl);
        }
    }
    return out;
}

// ---------------------------------------------------------------------------------------------
// Field classification: which parts of a stock document this importer (like the reference) uses
// ---------------------------------------------------------------------------------------------
struct FieldClass { const char* key; StockJsonField cls; };

constexpr FieldClass kStockFields[] = {
    // Read
    {"schemaVersion", StockJsonField::Read}, {"id", StockJsonField::Read}, {"name", StockJsonField::Read},
    {"nativeFormatID", StockJsonField::Read}, {"referenceIlluminantKelvin", StockJsonField::Read},
    {"spectral", StockJsonField::Read}, {"sensitivityFloor", StockJsonField::Read}, {"curves", StockJsonField::Read},
    {"development", StockJsonField::Read}, {"isMonochrome", StockJsonField::Read}, {"isReversal", StockJsonField::Read},
    {"isReflectionPrint", StockJsonField::Read}, {"emulsionDiffusionMM", StockJsonField::Read},
    {"couplerInhibition", StockJsonField::Read}, {"couplerReleaseGamma", StockJsonField::Read},
    {"couplerReleaseKappa", StockJsonField::Read}, {"adjacencyRadiusMM", StockJsonField::Read},
    {"adjacencyStrength", StockJsonField::Read}, {"donorLayers", StockJsonField::Read},
    {"granularityReadDensity", StockJsonField::Read},
    {"grainStrength", StockJsonField::Read}, {"grainSizeMM", StockJsonField::Read},
    {"grainLayerWeights", StockJsonField::Read}, {"grainLumaCorrelation", StockJsonField::Read},
    {"grainMottleShare", StockJsonField::Read}, {"grainMottleSizeRatio", StockJsonField::Read},
    {"grainDensityLaw", StockJsonField::Read}, {"grainDensityProfile", StockJsonField::Read},
    {"crystalGrainPopulation", StockJsonField::Read}, {"grainReversalProfile", StockJsonField::Read},
    {"grainFogDensity", StockJsonField::Read}, {"halationStrength", StockJsonField::Read},
    {"halationLookScale", StockJsonField::Read}, {"halationHazeMM", StockJsonField::Read},
    // Metadata
    {"subtitle", StockJsonField::Metadata}, {"sheetNotches", StockJsonField::Metadata},
    {"edgePrinting", StockJsonField::Metadata}, {"isExample", StockJsonField::Metadata},
    {"nativePrintMedium", StockJsonField::Metadata}, {"spectralLineage", StockJsonField::Metadata},
    // Not modelled by this engine
    {"sensitivity", StockJsonField::NotModelled},
    {"flare", StockJsonField::NotModelled}, {"emulsionDiffusionSecondaryMM", StockJsonField::Read},
    {"emulsionDiffusionPrimaryShare", StockJsonField::Read}, {"mtfLumaShare", StockJsonField::NotModelled},
    {"lumaDiffusionMM", StockJsonField::NotModelled}, {"couplerGeometry", StockJsonField::NotModelled},
    {"couplerDiffusionMM", StockJsonField::NotModelled}, {"chromaticFringeAmount", StockJsonField::NotModelled},
    {"chromaticFringeRadiusMM", StockJsonField::NotModelled},
    {"adjacencyModel", StockJsonField::NotModelled}, {"grainLayerSizeRatio", StockJsonField::NotModelled},
    {"halationProfile", StockJsonField::Read},
    {"layeredTransport", StockJsonField::Read}, {"estimatedHalationProfile", StockJsonField::NotModelled},
    {"halationReturnMatrix", StockJsonField::Read}, {"paperCurve", StockJsonField::NotModelled},
    {"paperMidDensity", StockJsonField::NotModelled}, {"reciprocityFailure", StockJsonField::NotModelled},
};

// Per development condition: read, metadata, and not modelled.
constexpr FieldClass kConditionFields[] = {
    {"stops", StockJsonField::Read}, {"curves", StockJsonField::Read}, {"couplerScale", StockJsonField::Read},
    {"adjacencyStrength", StockJsonField::Read}, {"donorCurves", StockJsonField::Read},
    {"grainStrength", StockJsonField::Read}, {"grainSizeMM", StockJsonField::Read},
    {"grainLayerWeights", StockJsonField::Read}, {"grainFogDensity", StockJsonField::Read},
    {"label", StockJsonField::Metadata}, {"timeMinutes", StockJsonField::Metadata},
    {"exposureIndex", StockJsonField::Metadata}, {"basis", StockJsonField::Metadata},
    {"basisStock", StockJsonField::Metadata},
    {"couplerGeometry", StockJsonField::NotModelled},
};

template <size_t N>
StockJsonField classify(const FieldClass (&table)[N], std::string_view key) noexcept {
    for (const FieldClass& f : table) if (key == f.key) return f.cls;
    return StockJsonField::Unknown;
}

// Names every present field that cannot affect this film's render here, as the reference ignores it.
void reportIgnoredFields(Ctx& ctx, const JsonValue& stock, bool isMono, bool isRev) {
    if (!ctx.ignored || !stock.isObject()) return;
    std::vector<std::string> notModelled, unknown, unusedForKind;
    auto note = [](std::vector<std::string>& list, std::string name) {
        if (std::find(list.begin(), list.end(), name) == list.end()) list.push_back(std::move(name));
    };
    for (const auto& [key, value] : stock.members()) {
        if (value.isNull()) continue;
        switch (classify(kStockFields, key)) {
            case StockJsonField::NotModelled: note(notModelled, key); break;
            case StockJsonField::Unknown:     note(unknown, key); break;
            default: break;
        }
    }
    // Read only for some kinds of film (the reference's per-kind tables).
    const bool isNeg = !isMono && !isRev;
    auto unusedIf = [&](bool unused, const char* key) {
        if (unused && member(stock, key)) note(unusedForKind, key);
    };
    unusedIf(!isNeg, "halationHazeMM");
    unusedIf(isRev && !isMono, "grainMottleShare");
    unusedIf(isRev && !isMono, "grainMottleSizeRatio");
    unusedIf(isMono, "grainLumaCorrelation");
    unusedIf(isMono, "grainLayerWeights");
    unusedIf(isMono, "couplerInhibition");
    unusedIf(isMono, "couplerReleaseGamma");
    unusedIf(isMono, "couplerReleaseKappa");
    unusedIf(isMono, "donorLayers");
    unusedIf(isMono, "halationReturnMatrix");
    if (const JsonValue* dev = member(stock, "development"); dev && dev->isObject()) {
        if (const JsonValue* conds = member(*dev, "conditions"); conds && conds->isArray()) {
            for (const JsonValue& c : conds->array()) {
                if (!c.isObject()) continue;
                for (const auto& [key, value] : c.members()) {
                    if (value.isNull()) continue;
                    const StockJsonField cls = classify(kConditionFields, key);
                    if (cls == StockJsonField::NotModelled) note(notModelled, "development.conditions[]." + key);
                    if (cls == StockJsonField::Unknown) note(unknown, "development.conditions[]." + key);
                }
            }
        }
    }
    auto joined = [](const std::vector<std::string>& list) {
        std::string out;
        for (const std::string& k : list) out += (out.empty() ? "" : ", ") + k;
        return out;
    };
    if (!notModelled.empty()) ctx.warn("not modelled by this engine, ignored: " + joined(notModelled));
    if (!unusedForKind.empty()) ctx.warn("not used for this kind of film, ignored: " + joined(unusedForKind));
    if (!unknown.empty()) ctx.warn("unknown fields, ignored: " + joined(unknown));
    for (auto* list : {&notModelled, &unusedForKind, &unknown}) {
        ctx.ignored->insert(ctx.ignored->end(), list->begin(), list->end());
    }
    std::sort(ctx.ignored->begin(), ctx.ignored->end());
}

struct RawCondition {
    double                 stops = 0.0;
    std::vector<CurveSpec> curves;
    double                 coupler_scale = 1.0;
    bool                   has_coupler_scale = false;
    bool                   has_adj_strength = false;
    double                 adj_strength = 0.0;
    std::vector<CurveSpec> donor_curves;
    bool                   has_grain_strength = false;
    double                 grain_strength = 0.0;
    bool                   has_grain_size_mm = false;
    double                 grain_size_mm = 0.0;
    bool                   has_grain_fog_density = false;
    double                 grain_fog_density = 0.0;
    Spec                   grain_layer_weights;
};

// ---------------------------------------------------------------------------------------------
// reference: import_film_stock
// ---------------------------------------------------------------------------------------------
bool importFilmStock(Ctx& ctx, const JsonValue& stock, std::string_view id_override, StockOut& out, std::string& source_id) {
    if (!stock.isObject()) { ctx.fail("the stock document must be a JSON object"); return false; }

    if (const JsonValue* sv = member(stock, "schemaVersion")) {
        const double version = requireNumber(ctx, sv, "schemaVersion");
        if (!ctx.ok()) return false;
        if (!(version >= 1.0 && version <= 4.0)) {
            char text[48];
            std::snprintf(text, sizeof(text), "%.6g", version);
            ctx.fail(std::string("schemaVersion ") + text +
                     " is not supported; this engine reads stock schema versions 1 to 4");
            return false;
        }
    }

    const std::string sid = requireString(ctx, member(stock, "id"), "id");
    if (!ctx.ok()) return false;
    source_id = sid;
    const JsonValue* nameV = member(stock, "name");
    const std::string name = nameV ? requireString(ctx, nameV, "name") : sid;
    const bool isMono = boolField(ctx, stock, "isMonochrome", "isMonochrome");
    const bool isRev  = boolField(ctx, stock, "isReversal", "isReversal");
    const bool reflFlag = boolField(ctx, stock, "isReflectionPrint", "isReflectionPrint");
    const bool isRefl = reflFlag && isRev;
    const double refKelvin = numberOr(ctx, stock, "referenceIlluminantKelvin", 5500.0, "referenceIlluminantKelvin");
    if (!ctx.ok()) return false;

    std::string fmtId = "35mm";
    if (const JsonValue* f = member(stock, "nativeFormatID"); truthy(f)) {
        fmtId = requireString(ctx, f, "nativeFormatID");
        if (!ctx.ok()) return false;
    }
    const GaugePreset* gauge = nullptr;
    for (const GaugePreset& g : kGaugePresets) if (fmtId == g.id) gauge = &g;
    if (!gauge) {
        ctx.warn("nativeFormatID '" + fmtId + "' has no gauge preset; using 35mm (36 x 24 mm)");
        for (const GaugePreset& g : kGaugePresets) if (std::strcmp(g.id, "35mm") == 0) gauge = &g;
    }
    const double iso = inferStockIso(sid, name);

    if (isMono && isRev) {
        ctx.warn("isMonochrome and isReversal are both set; a monochrome stock is always imported as negative-working");
    }
    if (reflFlag && !isRev) {
        ctx.warn("isReflectionPrint is ignored unless isReversal is also set");
    }
    reportIgnoredFields(ctx, stock, isMono, isRev);

    std::string spectralKind;
    const StockSpectral spectral = resolveStockSpectral(ctx, stock, sid, spectralKind);
    if (!ctx.ok()) return false;

    const size_t curvesNeeded = isMono ? 1 : 3;
    // The reference development (stops = 0) is the stock's own curves.
    const std::vector<CurveSpec> ref = parseCurveList(ctx, member(stock, "curves"), "curves", curvesNeeded);
    if (!ctx.ok()) return false;
    std::vector<RawCondition> rawConds;
    {
        RawCondition refCond;
        refCond.stops = 0.0;
        refCond.curves = ref;
        refCond.coupler_scale = 1.0;
        rawConds.push_back(std::move(refCond));
    }
    if (const JsonValue* dev = member(stock, "development"); truthy(dev)) {
        if (!dev->isObject()) { ctx.fail("field 'development' must be an object"); return false; }
        if (const JsonValue* conds = member(*dev, "conditions"); truthy(conds)) {
            if (!conds->isArray()) { ctx.fail("field 'development.conditions' must be an array"); return false; }
            for (size_t i = 0; i < conds->array().size(); ++i) {
                const JsonValue& cspec = conds->array()[i];
                const std::string path = "development.conditions[" + std::to_string(i) + "]";
                if (!cspec.isObject()) { ctx.fail("field '" + path + "' must be an object"); return false; }
                RawCondition rc;
                rc.stops = requireNumber(ctx, member(cspec, "stops"), path + ".stops");
                if (!ctx.ok()) return false;
                if (std::fabs(rc.stops) < 1e-4) continue;
                rc.curves = parseCurveList(ctx, member(cspec, "curves"), path + ".curves", curvesNeeded);
                if (const JsonValue* cs = member(cspec, "couplerScale"); cs && !cs->isNull()) {
                    rc.has_coupler_scale = true;
                    rc.coupler_scale = requireNumber(ctx, cs, path + ".couplerScale");
                }
                if (const JsonValue* cadj = member(cspec, "adjacencyStrength"); cadj && !cadj->isNull()) {
                    rc.has_adj_strength = true;
                    rc.adj_strength = pyRound(clampd(requireNumber(ctx, cadj, path + ".adjacencyStrength"), 0.0, 4.0), 6);
                }
                if (const JsonValue* cdc = member(cspec, "donorCurves"); cdc && !cdc->isNull()) {
                    if (!cdc->isArray()) { ctx.fail("field '" + path + ".donorCurves' must be an array"); return false; }
                    for (size_t di = 0; di < cdc->array().size() && di < 3u && ctx.ok(); ++di) {
                        rc.donor_curves.push_back(parseCurveSpec(ctx, cdc->array()[di], path + ".donorCurves[" + std::to_string(di) + "]"));
                    }
                }
                if (const JsonValue* gv = member(cspec, "grainStrength"); gv && !gv->isNull()) {
                    rc.has_grain_strength = true;
                    rc.grain_strength = requireNumber(ctx, gv, path + ".grainStrength");
                }
                if (const JsonValue* sv = member(cspec, "grainSizeMM"); sv && !sv->isNull()) {
                    rc.has_grain_size_mm = true;
                    rc.grain_size_mm = requireNumber(ctx, sv, path + ".grainSizeMM");
                }
                if (const JsonValue* fv = member(cspec, "grainFogDensity"); fv && !fv->isNull()) {
                    rc.has_grain_fog_density = true;
                    rc.grain_fog_density = requireNumber(ctx, fv, path + ".grainFogDensity");
                }
                if (const JsonValue* lv = member(cspec, "grainLayerWeights"); lv && !lv->isNull()) {
                    Spec lw = requireNumberList(ctx, lv, path + ".grainLayerWeights");
                    if (lw.size() > 3) lw.resize(3);
                    rc.grain_layer_weights = std::move(lw);
                }
                if (!ctx.ok()) return false;
                rawConds.push_back(std::move(rc));
            }
        }
    }
    std::stable_sort(rawConds.begin(), rawConds.end(),
                     [](const RawCondition& a, const RawCondition& b) { return a.stops < b.stops; });

    Spec baseDirFlat;
    if (const JsonValue* ci = stock.find("couplerInhibition")) {
        if (!ci->isArray()) { ctx.fail("field 'couplerInhibition' must be a 3 x 3 array of numbers"); return false; }
        for (size_t r = 0; r < ci->array().size(); ++r) {
            const Spec row = requireNumberList(ctx, &ci->array()[r], "couplerInhibition[" + std::to_string(r) + "]");
            if (!ctx.ok()) return false;
            baseDirFlat.insert(baseDirFlat.end(), row.begin(), row.end());
        }
    } else {
        baseDirFlat.assign(9, 0.0);
    }
    Spec baseKappa = numberListOr(ctx, stock, "couplerReleaseKappa", {1.0, 1.0, 1.0}, "couplerReleaseKappa");
    for (double& v : baseKappa) v = pyMax(v, 1e-4);
    Spec baseGamma = numberListOr(ctx, stock, "couplerReleaseGamma", {1.0, 1.0, 1.0}, "couplerReleaseGamma");
    for (double& v : baseGamma) v = pyMax(v, 0.1);
    const double adjRad = pyMax(0.0, pyMin(5.0, numberOr(ctx, stock, "adjacencyRadiusMM", 0.0, "adjacencyRadiusMM")));
    const double baseAdjStrength = pyRound(clampd(numberOr(ctx, stock, "adjacencyStrength", 0.0, "adjacencyStrength"), 0.0, 4.0), 6);

    auto fillConditionChemistry = [&](const RawCondition& rc, Spec& outDir, double& outAdjRad) {
        double effCscale = rc.coupler_scale;
        outAdjRad = adjRad;
        if (std::fabs(rc.stops) > 1e-4) {
            if (!rc.has_coupler_scale) {
                effCscale = clampd(1.0 + 0.06 * rc.stops, 0.75, 1.30);
            }
            outAdjRad = clampd(adjRad * clampd(std::pow(1.12, rc.stops), 0.70, 1.60), 0.0, 5.0);
        }
        outDir.clear();
        outDir.reserve(baseDirFlat.size());
        for (double v : baseDirFlat) outDir.push_back(v * effCscale);
    };
    auto applyConditionOverrides = [&](const RawCondition& rc, ConditionOut& cond) {
        if (rc.has_grain_strength) cond.grain_strength_override = clampd(rc.grain_strength, 0.0, 1.0);
        if (rc.has_grain_size_mm) cond.grain_size_mm_override = clampd(rc.grain_size_mm, 0.0, 1.0);
        if (rc.has_grain_fog_density) cond.grain_fog_density_override = clampd(rc.grain_fog_density, 0.0, 1.0);
        if (rc.grain_layer_weights.size() == 3) cond.grain_layer_weights_override = rc.grain_layer_weights;
        if (rc.has_adj_strength) cond.adjacency_strength_override = clampd(rc.adj_strength, 0.0, 4.0);
    };

    auto sampleDonorActivationCurve = [](const CurveSpec& cspec) -> CurveOut {
        CurveOut outC;
        outC.layer = LayerKind::Donor;
        outC.basis = DensityBasis::AnalyticalNet;
        const double dmin = cspec.dMin;
        const double rng  = pyMax(curveSpecDmax(cspec) - dmin, 1e-6);
        outC.log_h.reserve(121);
        outC.density.reserve(121);
        for (int i = 0; i < 121; ++i) {
            const double lh  = -3.5 + 6.0 * static_cast<double>(i) / 120.0;
            const double act = clampd((evalCurveSpec(cspec, lh) - dmin) / rng, 0.0, 1.0);
            outC.log_h.push_back(pyRound(lh, 6));
            outC.density.push_back(pyRound(act, 6));
        }
        return outC;
    };

    if (!isMono) {
        if (const JsonValue* dl = member(stock, "donorLayers"); dl && !dl->isNull()) {
            if (!dl->isArray()) { ctx.fail("field 'donorLayers' must be an array"); return false; }
            for (size_t di = 0; di < dl->array().size() && di < 3u && ctx.ok(); ++di) {
                const JsonValue& dspec = dl->array()[di];
                const std::string dp = "donorLayers[" + std::to_string(di) + "]";
                if (!dspec.isObject()) { ctx.fail("field '" + dp + "' must be an object"); return false; }
                Spec dsens = requireSpectrum(ctx, member(dspec, "sensitivity"), dp + ".sensitivity");
                if (!ctx.ok()) return false;
                for (double& v : dsens) v = pyMax(0.0, v);
                if (!(pyMaxOf(dsens) > 0.0)) continue;
                Spec dinhib = numberListOr(ctx, dspec, "inhibition", {}, dp + ".inhibition");
                if (!ctx.ok()) return false;
                dinhib.insert(dinhib.end(), {0.0, 0.0, 0.0});
                dinhib.resize(3);
                for (double& v : dinhib) v = pyRound(v, 6);
                const double dkappa = pyRound(pyMax(numberIfPresent(ctx, dspec, "releaseKappa", 1.0, dp + ".releaseKappa"), 1e-4), 6);
                const double dgamma = pyRound(pyMax(numberIfPresent(ctx, dspec, "releaseGamma", 1.0, dp + ".releaseGamma"), 0.1), 6);
                const JsonValue* dcv = member(dspec, "curve");
                if (!dcv) { ctx.fail("missing required field '" + dp + ".curve'"); return false; }
                const CurveSpec dcspec = parseCurveSpec(ctx, *dcv, dp + ".curve");
                if (!ctx.ok()) return false;
                DonorOut dout;
                if (const JsonValue* nv = member(dspec, "name"); nv && !nv->isNull()) {
                    dout.name = requireString(ctx, nv, dp + ".name");
                } else {
                    dout.name = "Donor" + std::to_string(di);
                }
                if (!ctx.ok()) return false;
                dout.sensitivity   = std::move(dsens);
                dout.inhibition    = std::move(dinhib);
                dout.release_kappa = dkappa;
                dout.release_gamma = dgamma;
                dout.curve         = sampleDonorActivationCurve(dcspec);
                out.donor_layers.push_back(std::move(dout));
            }
        }
    }

    Spec mtfRaw = numberListOr(ctx, stock, "emulsionDiffusionMM", {0.006, 0.005, 0.005}, "emulsionDiffusionMM");
    const double halLookScale = pyMax(0.0, numberIfPresent(ctx, stock, "halationLookScale", 1.0, "halationLookScale"));
    Spec halStrength = numberListOr(ctx, stock, "halationStrength", {0.0, 0.0, 0.0}, "halationStrength");
    if (!ctx.ok()) return false;
    for (double& v : halStrength) v = pyMax(0.0, v) * halLookScale;
    halStrength.insert(halStrength.end(), {0.0, 0.0, 0.0});
    halStrength.resize(3);
    if (mtfRaw.empty()) { ctx.fail("field 'emulsionDiffusionMM' must not be empty"); return false; }
    // Two-scale emulsion MTF, share * G(primary) + (1 - share) * G(secondary) per layer; mirrors
    // mtf_two_scale in ffpack_import.py: written only where some layer has a second scale.
    Spec mtfShareRaw = numberListOr(ctx, stock, "emulsionDiffusionPrimaryShare", {}, "emulsionDiffusionPrimaryShare");
    Spec mtfSecondaryRaw = numberListOr(ctx, stock, "emulsionDiffusionSecondaryMM", {}, "emulsionDiffusionSecondaryMM");
    if (!ctx.ok()) return false;
    for (double& v : mtfShareRaw) v = pyMin(pyMax(v, 0.0), 1.0);
    for (double& v : mtfSecondaryRaw) v = pyMax(v, 0.0);
    if (mtfSecondaryRaw.empty()) {
        for (const UnfittedCatalogMtf& fb : kUnfittedCatalogMtf) {
            if (sid == fb.id) {
                mtfRaw          = {fb.m1[0], fb.m1[1], fb.m1[2]};
                mtfSecondaryRaw = {fb.m2[0], fb.m2[1], fb.m2[2]};
                mtfShareRaw     = {fb.share[0], fb.share[1], fb.share[2]};
                break;
            }
        }
    }
    const Spec mtfFirst3(mtfRaw.begin(), mtfRaw.begin() + static_cast<std::ptrdiff_t>(std::min(mtfRaw.size(), size_t{3})));
    const TurbidityFields turb = deriveEmulsionTurbidity(ctx, stock, iso, isMono, isRev, isRefl);
    Spec haloReturnMat;
    const bool hasHaloReturnMat = extractHaloReturnMatrix(ctx, stock, isMono, haloReturnMat);
    const DerivedBaseHalation derivedHalo = deriveBaseHalation(ctx, stock, isMono, halLookScale, halStrength);
    if (!ctx.ok()) return false;
    if (derivedHalo.valid) halStrength = derivedHalo.strength_rgb;
    const auto setMtfTwoScale = [&](size_t layers) {
        Spec share(layers, 1.0), secondary(layers, 0.0);
        bool any = false;
        for (size_t i = 0; i < layers; ++i) {
            if (i < mtfShareRaw.size()) share[i] = mtfShareRaw[i];
            if (i < mtfSecondaryRaw.size()) secondary[i] = mtfSecondaryRaw[i];
            any = any || share[i] < 1.0;
        }
        out.has_mtf_two_scale = any;
        if (any) { out.mtf_primary_share = share; out.mtf_secondary_sigma_mm = secondary; }
    };

    out.id               = id_override.empty() ? sid : std::string(id_override);
    out.display_name     = name;
    out.iso              = iso;
    out.reference_kelvin = refKelvin;
    out.thickness_um     = gauge->thickness_um;
    out.refractive_index = gauge->n;
    out.gauge_w          = gauge->w;
    out.gauge_h          = gauge->h;

    auto grainStrengthOr = [&](double fallback) { return clampd(numberIfPresent(ctx, stock, "grainStrength", fallback, "grainStrength"), 0.0, 1.0); };
    auto grainSizeOr     = [&](double fallback) { return clampd(numberIfPresent(ctx, stock, "grainSizeMM", fallback, "grainSizeMM"), 0.0, 1.0); };

    // ---- Monochrome silver ---------------------------------------------------------------------
    if (isMono) {
        const double refDmin = ref[0].dMin;
        Spec monoSens(kBands);
        for (size_t i = 0; i < static_cast<size_t>(kBands); ++i) monoSens[i] = pyMax(0.0, spectral.sens[0][i]);
        if (pyMaxOf(monoSens) <= 0.0) {
            for (size_t i = 0; i < static_cast<size_t>(kBands); ++i) monoSens[i] = pyMax(0.0, spectral.sens[1][i]);
        }
        // The reference would write a film that can never be exposed; refuse it instead.
        if (!(pyMaxOf(monoSens) > 0.0)) {
            ctx.fail("the spectral sensitivity is zero at every wavelength");
            return false;
        }
        for (const RawCondition& rc : rawConds) {
            ConditionOut cond;
            cond.stops = rc.stops;
            CurveOut curve;
            curve.layer = LayerKind::Mono;
            curve.basis = DensityBasis::AnalyticalNet;
            for (int i = 0; i < 121; ++i) {
                const double lh = -3.0 + 6.0 * static_cast<double>(i) / 120.0;
                // The push/pull base fog above the reference minimum density is preserved.
                curve.log_h.push_back(pyRound(lh, 6));
                curve.density.push_back(pyRound(pyMax(0.0, evalCurveSpec(rc.curves[0], lh) - refDmin), 6));
            }
            cond.curves.push_back(std::move(curve));
            Spec unusedDir;
            double effAdjRad = adjRad;
            fillConditionChemistry(rc, unusedDir, effAdjRad);
            cond.has_adjacency = true;
            cond.adjacency_radius_mm = effAdjRad;
            cond.adjacency_strength  = rc.has_adj_strength ? rc.adj_strength : baseAdjStrength;
            applyConditionOverrides(rc, cond);
            out.conditions.push_back(std::move(cond));
        }
        // Published B&W sensitometry is calibrated in diffuse visual density.
        out.polarity  = Polarity::Negative;
        out.unit_dyes = {Spec(kBands, 1.0)};
        out.callier_q = {1.42};
        out.base_mask_spectrum = Spec(kBands, refDmin);
        const HaloStackMeta hmeta = extractHaloStackMeta(stock, true, false, false, out.base_mask_spectrum, halStrength,
                                                         gauge->thickness_um, gauge->n, {8.0, 8.0, 8.0});
        out.thickness_um         = hmeta.thickness_um;
        out.refractive_index     = hmeta.refractive_index;
        out.has_backing_absorber = hmeta.has_backing_absorber;
        out.backing_absorber     = hmeta.backing_absorber;
        const double hw = pyMin(halStrength[0], 1.0);
        out.emulsion_depths_um = hmeta.emulsion_depths_um;
        out.mtf_sigma_mm       = {mtfRaw[0]};
        setMtfTwoScale(1);
        out.has_halo_shape     = true;
        out.halo_components_mm = derivedHalo.valid ? derivedHalo.components_mm : Spec{0.05};
        out.halo_weights       = derivedHalo.valid ? derivedHalo.weights : Spec{pyRound(hw, 6)};
        out.halo_strength_rgb  = {pyRound(halStrength[0], 8)};
        out.turb_near_sigma_mm = turb.near_sigma_mm;
        out.turb_wide_sigma_mm = turb.wide_sigma_mm;
        out.turb_near_share    = turb.near_share;
        out.turb_strength_rgb  = turb.strength_rgb;
        out.backing_kind       = hmeta.backing_kind;
        out.halo_stack_params  = hmeta.halo_stack_params;
        out.spectral_sensitivities = {monoSens};
        out.grain = extractGrainPhysics(ctx, stock, 1, 0.03);
        out.rms_at_d1           = grainStrengthOr(0.015);
        out.clump_radius_mm     = grainSizeOr(0.0055);
        out.has_mottle          = true;
        out.mottle_share        = clampd(numberIfPresent(ctx, stock, "grainMottleShare", 0.12, "grainMottleShare"), 0.0, 1.0);
        out.mottle_radius_ratio = clampd(numberIfPresent(ctx, stock, "grainMottleSizeRatio", 4.0, "grainMottleSizeRatio"), 2.0, 64.0);
        out.luma_corr_share     = 1.0;
        out.layer_weights       = {1.0, 1.0, 1.0};
        return ctx.ok();
    }

    // ---- Colour stocks -------------------------------------------------------------------------
    // The reference would write a layer that can never be exposed; refuse it instead.
    for (size_t c = 0; c < 3; ++c) {
        if (!(pyMaxOf(spectral.sens[c]) > 0.0)) {
            ctx.fail("spectral layer sensitivity " + std::to_string(c) + " is zero at every wavelength");
            return false;
        }
    }
    const Spec3& dyesRaw = spectral.dyes;
    Vec3 dyePeaks;
    Spec3 unitDyes;
    for (size_t c = 0; c < 3; ++c) {
        dyePeaks[c] = pyMaxOf(dyesRaw[c]);
        if (!(dyePeaks[c] > 0.0)) {
            ctx.fail("spectral image dye " + std::to_string(c) + " has no positive density at any wavelength");
            return false;
        }
        unitDyes[c].resize(kBands);
        for (size_t i = 0; i < static_cast<size_t>(kBands); ++i) unitDyes[c][i] = dyesRaw[c][i] / dyePeaks[c];
    }
    const Vec3 refDmins{ref[0].dMin, ref[1].dMin, ref[2].dMin};
    static const LayerKind kLayers[3] = {LayerKind::Red, LayerKind::Green, LayerKind::Blue};

    bool anyDir = false;
    for (double v : baseDirFlat) if (std::fabs(v) > 1e-6) anyDir = true;

    if (isRev) {
        // Positive transparency or integral instant reflection print.
        const double baseDmin = pyMin(pyMin(refDmins[0], refDmins[1]), refDmins[2]);
        const double maxDmin  = pyMax(pyMax(refDmins[0], refDmins[1]), refDmins[2]);
        const bool useFittedSaBase = (!isRefl) && (spectralKind != "color") && (maxDmin - baseDmin > 1e-4);
        const Spec baseSpec = useFittedSaBase ? fitSmoothStatusABase(ctx, refDmins) : Spec(kBands, baseDmin);
        if (!ctx.ok()) return false;
        Spec lhGrid(166);
        for (int i = 0; i < 166; ++i) lhGrid[static_cast<size_t>(i)] = -3.0 + 5.5 * static_cast<double>(i) / 165.0;

        for (const RawCondition& rc : rawConds) {
            const std::vector<CurveSpec>& cs = rc.curves;
            const Vec3 dmaxes{curveSpecDmax(cs[0]), curveSpecDmax(cs[1]), curveSpecDmax(cs[2])};
            ConditionOut cond;
            cond.stops = rc.stops;
            if (isRefl) {
                // Integral instant print: cubic neutral alignment, analytical net densities.
                const auto cubic = fitCubicNeutralBasis(cs, true);
                for (size_t c = 0; c < 3; ++c) {
                    const double a0 = cubic[c][0], a1 = cubic[c][1], a2 = cubic[c][2], a3 = cubic[c][3];
                    CurveOut curve;
                    curve.layer = kLayers[c];
                    curve.basis = DensityBasis::AnalyticalNet;
                    for (double lh : lhGrid) {
                        const double formed  = evalCurveSpec(cs[c], lh);
                        const double dev     = cs[c].dMin + dmaxes[c] - formed;
                        const double aligned = pyMax(0.0, a0 + a1 * dev + a2 * dev * dev + a3 * dev * dev * dev);
                        const double dNet    = pyMax(0.0, aligned - baseDmin) * dyePeaks[c];
                        curve.log_h.push_back(pyRound(lh, 6));
                        curve.density.push_back(pyRound(dNet, 6));
                    }
                    cond.curves.push_back(std::move(curve));
                }
            } else if (spectralKind == "color") {
                // Generated reversal with partitioned family dyes: analytical net directly.
                for (size_t c = 0; c < 3; ++c) {
                    CurveOut curve;
                    curve.layer = kLayers[c];
                    curve.basis = DensityBasis::AnalyticalNet;
                    for (double lh : lhGrid) {
                        const double formed = evalCurveSpec(cs[c], lh);
                        const double dNet   = pyMax(0.0, (cs[c].dMin + dmaxes[c] - formed) - baseDmin) * dyePeaks[c];
                        curve.log_h.push_back(pyRound(lh, 6));
                        curve.density.push_back(pyRound(dNet, 6));
                    }
                    cond.curves.push_back(std::move(curve));
                }
            } else {
                // Measured reversal: exact Status A complement. If any knot leaves the non-negative
                // dye cone by more than 5e-4 D, the whole condition is projected onto it instead.
                const Spec3& saW = statusAWeights81();
                std::vector<Vec3> rawTriples;
                rawTriples.reserve(lhGrid.size());
                for (double lh : lhGrid) {
                    Vec3 triple;
                    for (size_t c = 0; c < 3; ++c) {
                        const double formed = evalCurveSpec(cs[c], lh);
                        triple[c] = useFittedSaBase
                            ? pyMax(0.0, (cs[c].dMin - refDmins[c]) + (dmaxes[c] - formed))
                            : pyMax(0.0, (cs[c].dMin + dmaxes[c] - formed) - baseDmin);
                    }
                    rawTriples.push_back(triple);
                }
                const StatusAUnmixer unmixer(unitDyes, baseSpec, saW);
                double maxUnmixErr = 0.0;
                std::vector<Vec3> unmixed;
                unmixed.reserve(rawTriples.size());
                for (const Vec3& triple : rawTriples) {
                    Vec3 d;
                    const double err = unmixer.unmix(triple, d);
                    maxUnmixErr = pyMax(maxUnmixErr, err);
                    unmixed.push_back(d);
                }
                const bool statusA = (maxUnmixErr <= 5e-4);
                const std::vector<Vec3>& source = statusA ? rawTriples : unmixed;
                for (size_t c = 0; c < 3; ++c) {
                    CurveOut curve;
                    curve.layer = kLayers[c];
                    curve.basis = statusA ? DensityBasis::StatusA : DensityBasis::AnalyticalNet;
                    for (size_t i = 0; i < lhGrid.size(); ++i) {
                        curve.log_h.push_back(pyRound(lhGrid[i], 6));
                        curve.density.push_back(pyRound(source[i][c], 6));
                    }
                    cond.curves.push_back(std::move(curve));
                }
            }
            const double condAdj = rc.has_adj_strength ? rc.adj_strength : baseAdjStrength;
            double effAdjRad = adjRad;
            Spec condDir;
            fillConditionChemistry(rc, condDir, effAdjRad);
            if (anyDir) {
                cond.has_dir = true;
                cond.dir_matrix = std::move(condDir);
                cond.dir_kappa = baseKappa;
                cond.dir_gamma = baseGamma;
            }
            if (anyDir || condAdj > 1e-6 || !out.donor_layers.empty()) {
                cond.has_adjacency = true;
                cond.adjacency_radius_mm = effAdjRad;
            }
            cond.adjacency_strength = condAdj;
            if (!rc.donor_curves.empty() && !out.donor_layers.empty()) {
                const size_t nDC = std::min(rc.donor_curves.size(), out.donor_layers.size());
                for (size_t di = 0; di < nDC; ++di) {
                    cond.donor_curves.push_back(sampleDonorActivationCurve(rc.donor_curves[di]));
                }
            }
            applyConditionOverrides(rc, cond);
            out.conditions.push_back(std::move(cond));
        }

        out.polarity  = Polarity::Positive;
        out.unit_dyes = {unitDyes[0], unitDyes[1], unitDyes[2]};
        out.callier_q = {1.0, 1.0, 1.0};
        out.base_mask_spectrum = baseSpec;
        const HaloStackMeta hmeta = extractHaloStackMeta(stock, false, true, isRefl, baseSpec, halStrength,
                                                         gauge->thickness_um, gauge->n, {12.0, 7.0, 3.0});
        out.thickness_um         = hmeta.thickness_um;
        out.refractive_index     = hmeta.refractive_index;
        out.has_backing_absorber = hmeta.has_backing_absorber;
        out.backing_absorber     = hmeta.backing_absorber;
        out.emulsion_depths_um = hmeta.emulsion_depths_um;
        out.mtf_sigma_mm       = mtfFirst3;
        setMtfTwoScale(3);
        out.halo_strength_rgb  = {pyRound(halStrength[0], 8), pyRound(halStrength[1], 8), pyRound(halStrength[2], 8)};
        if (pyMaxOf(halStrength) > 0.0) {
            out.has_halo_shape     = true;
            out.halo_components_mm = derivedHalo.valid ? derivedHalo.components_mm : Spec{0.035, 0.14};
            out.halo_weights       = derivedHalo.valid ? derivedHalo.weights
                : Spec{pyRound(halStrength[0] * 0.714, 6), pyRound(halStrength[0] * 0.286, 6)};
        }
        out.turb_near_sigma_mm     = turb.near_sigma_mm;
        out.turb_wide_sigma_mm     = turb.wide_sigma_mm;
        out.turb_near_share        = turb.near_share;
        out.turb_strength_rgb      = turb.strength_rgb;
        out.has_halo_return_matrix = hasHaloReturnMat;
        if (hasHaloReturnMat) out.halo_return_matrix_3x3 = haloReturnMat;
        out.backing_kind           = hmeta.backing_kind;
        out.halo_stack_params      = hmeta.halo_stack_params;
        out.spectral_sensitivities = {spectral.sens[0], spectral.sens[1], spectral.sens[2]};
        const double lumaCorr = numberIfPresent(ctx, stock, "grainLumaCorrelation", 0.55, "grainLumaCorrelation");
        Spec lw = numberListOr(ctx, stock, "grainLayerWeights", {1.0, 1.0, 1.15}, "grainLayerWeights");
        if (lw.size() > 3) lw.resize(3);
        out.grain = extractGrainPhysics(ctx, stock, 3, 0.02);
        out.rms_at_d1       = grainStrengthOr(0.008);
        out.clump_radius_mm = grainSizeOr(0.003);
        out.luma_corr_share = clampd(lumaCorr, 0.0, 1.0);
        out.layer_weights   = lw;
        return ctx.ok();
    }

    // ---- Colour negative -----------------------------------------------------------------------
    Spec baseSpec(kBands);
    if (spectral.has_base) {
        baseSpec = spectral.base;
    } else {
        for (size_t w = 0; w < static_cast<size_t>(kBands); ++w) {
            PySum s;
            for (size_t c = 0; c < 3; ++c) s.add(refDmins[c] * dyesRaw[c][w]);
            baseSpec[w] = s.value();
        }
    }
    for (const RawCondition& rc : rawConds) {
        ConditionOut cond;
        cond.stops = rc.stops;
        for (size_t c = 0; c < 3; ++c) {
            CurveOut curve;
            curve.layer = kLayers[c];
            curve.basis = DensityBasis::AnalyticalNet;
            for (int i = 0; i < 121; ++i) {
                const double lh = -3.5 + 6.0 * static_cast<double>(i) / 120.0;
                // The reference minimum density is subtracted so push/pull fog above it is preserved.
                const double dNet = pyMax(0.0, evalCurveSpec(rc.curves[c], lh) - refDmins[c]) * dyePeaks[c];
                curve.log_h.push_back(pyRound(lh, 6));
                curve.density.push_back(pyRound(dNet, 6));
            }
            cond.curves.push_back(std::move(curve));
        }
        cond.has_dir = true;
        double effAdjRad = adjRad;
        fillConditionChemistry(rc, cond.dir_matrix, effAdjRad);
        cond.dir_kappa = baseKappa;
        cond.dir_gamma = baseGamma;
        cond.has_adjacency = true;
        cond.adjacency_radius_mm = effAdjRad;
        cond.adjacency_strength  = rc.has_adj_strength ? rc.adj_strength : baseAdjStrength;
        if (!rc.donor_curves.empty() && !out.donor_layers.empty()) {
            const size_t nDC = std::min(rc.donor_curves.size(), out.donor_layers.size());
            for (size_t di = 0; di < nDC; ++di) {
                cond.donor_curves.push_back(sampleDonorActivationCurve(rc.donor_curves[di]));
            }
        }
        applyConditionOverrides(rc, cond);
        out.conditions.push_back(std::move(cond));
    }

    out.polarity  = Polarity::Negative;
    out.unit_dyes = {unitDyes[0], unitDyes[1], unitDyes[2]};
    {
        // Shared colloidal silver spectrum (sloped, normalised to a peak of 1).
        Spec silver(kBands);
        for (int i = 0; i < kBands; ++i) silver[static_cast<size_t>(i)] = 1.15 - 0.30 * ((wavelength(i) - 380.0) / 400.0);
        const double pk = pyMaxOf(silver);
        for (double& v : silver) v = v / pk;
        out.has_silver = true;
        out.silver_spectrum = std::move(silver);
    }
    out.has_mask_headroom = true;
    out.mask_headroom_d   = {pyRound(refDmins[0], 4), pyRound(refDmins[1], 4), pyRound(refDmins[2], 4)};
    out.callier_q         = {1.0, 1.0, 1.0, 1.45};
    out.base_mask_spectrum = baseSpec;
    const HaloStackMeta hmeta = extractHaloStackMeta(stock, false, false, false, baseSpec, halStrength,
                                                     gauge->thickness_um, gauge->n, {14.0, 8.0, 3.0});
    out.thickness_um         = hmeta.thickness_um;
    out.refractive_index     = hmeta.refractive_index;
    out.has_backing_absorber = hmeta.has_backing_absorber;
    out.backing_absorber     = hmeta.backing_absorber;
    out.has_haze      = true;
    out.haze_sigma_mm = pyMax(0.0, numberOr(ctx, stock, "halationHazeMM", 0.002, "halationHazeMM"));
    const double hw = pyMin(halStrength[0], 1.0);
    out.emulsion_depths_um = hmeta.emulsion_depths_um;
    out.mtf_sigma_mm       = mtfFirst3;
    setMtfTwoScale(3);
    out.has_halo_shape     = true;
    out.halo_components_mm = derivedHalo.valid ? derivedHalo.components_mm : Spec{0.035, 0.14};
    out.halo_weights       = derivedHalo.valid ? derivedHalo.weights
        : Spec{pyRound(pyMin(hw * 0.714, 0.5), 6), pyRound(pyMin(hw * 0.286, 0.25), 6)};
    out.halo_strength_rgb  = {pyRound(halStrength[0], 8), pyRound(halStrength[1], 8), pyRound(halStrength[2], 8)};
    out.turb_near_sigma_mm     = turb.near_sigma_mm;
    out.turb_wide_sigma_mm     = turb.wide_sigma_mm;
    out.turb_near_share        = turb.near_share;
    out.turb_strength_rgb      = turb.strength_rgb;
    out.has_halo_return_matrix = hasHaloReturnMat;
    if (hasHaloReturnMat) out.halo_return_matrix_3x3 = haloReturnMat;
    out.backing_kind           = hmeta.backing_kind;
    out.halo_stack_params      = hmeta.halo_stack_params;
    out.spectral_sensitivities = {spectral.sens[0], spectral.sens[1], spectral.sens[2]};
    const double lumaCorr = numberIfPresent(ctx, stock, "grainLumaCorrelation", 0.60, "grainLumaCorrelation");
    Spec lw = numberListOr(ctx, stock, "grainLayerWeights", {0.9, 1.0, 2.0}, "grainLayerWeights");
    if (lw.size() > 3) lw.resize(3);
    out.grain = extractGrainPhysics(ctx, stock, 0, 0.03);
    out.rms_at_d1           = grainStrengthOr(0.009);
    out.clump_radius_mm     = grainSizeOr(0.0045);
    out.has_mottle          = true;
    out.mottle_share        = clampd(numberIfPresent(ctx, stock, "grainMottleShare", 0.08, "grainMottleShare"), 0.0, 1.0);
    out.mottle_radius_ratio = clampd(numberIfPresent(ctx, stock, "grainMottleSizeRatio", 4.0, "grainMottleSizeRatio"), 2.0, 64.0);
    out.luma_corr_share     = clampd(lumaCorr, 0.0, 1.0);
    out.layer_weights       = lw;
    return ctx.ok();
}

// ---------------------------------------------------------------------------------------------
// FlatBuffers serialisation (the float32 narrowing the reference gets from flatc)
// ---------------------------------------------------------------------------------------------
float toFloat(double v) noexcept {
    if (std::isnan(v)) return std::numeric_limits<float>::quiet_NaN();
    if (v > static_cast<double>(FLT_MAX)) return std::numeric_limits<float>::infinity();
    if (v < -static_cast<double>(FLT_MAX)) return -std::numeric_limits<float>::infinity();
    return static_cast<float>(v);
}

std::vector<uint8_t> serializeStock(const StockOut& s) {
    flatbuffers::FlatBufferBuilder fbb(96 * 1024);

    auto floatVector = [&](const Spec& v) {
        std::vector<float> f(v.size());
        for (size_t i = 0; i < v.size(); ++i) f[i] = toFloat(v[i]);
        return fbb.CreateVector(f);
    };
    auto spectralCurve = [&](const Spec& v) {
        const auto values = floatVector(v);
        const auto spec = CreateSampledSpec(fbb, 380.0f, 5.0f, values);
        return CreateSpectralCurve(fbb, SpectralSource::SampledSpec, spec.Union());
    };
    auto spectralCurves = [&](const std::vector<Spec>& list) {
        std::vector<flatbuffers::Offset<SpectralCurve>> offs;
        offs.reserve(list.size());
        for (const Spec& v : list) offs.push_back(spectralCurve(v));
        return fbb.CreateVector(offs);
    };

    const std::string dyesId  = "dyes_" + s.id;
    const std::string baseId  = "base_" + s.id;
    const std::string optId   = "opt_" + s.id;
    const std::string sensId  = "sens_" + s.id;
    const std::string grainId = "grain_" + s.id;

    // DyeSet
    const auto dsId       = fbb.CreateString(dyesId);
    const auto dsDyes     = spectralCurves(s.unit_dyes);
    const auto dsSilver   = s.has_silver ? spectralCurve(s.silver_spectrum) : flatbuffers::Offset<SpectralCurve>{};
    const auto dsHeadroom = s.has_mask_headroom ? floatVector(s.mask_headroom_d) : flatbuffers::Offset<flatbuffers::Vector<float>>{};
    const auto dsCallier  = floatVector(s.callier_q);
    const auto dyeSet     = CreateDyeSet(fbb, dsId, s.polarity, dsDyes, dsSilver, dsHeadroom, dsCallier);

    // BaseSupport
    const auto bsId   = fbb.CreateString(baseId);
    const auto bsSpec = spectralCurve(s.base_mask_spectrum);
    const auto bsBack = s.has_backing_absorber ? spectralCurve(s.backing_absorber) : flatbuffers::Offset<SpectralCurve>{};
    const auto baseSupport = CreateBaseSupport(fbb, bsId, bsSpec, toFloat(s.thickness_um), toFloat(s.refractive_index),
                                               bsBack, s.has_haze ? toFloat(s.haze_sigma_mm) : 0.0f);

    // OpticalStack
    const auto osId     = fbb.CreateString(optId);
    const auto osDepths = floatVector(s.emulsion_depths_um);
    const auto osMtf    = floatVector(s.mtf_sigma_mm);
    const auto osComps  = s.has_halo_shape ? floatVector(s.halo_components_mm) : flatbuffers::Offset<flatbuffers::Vector<float>>{};
    const auto osWeights = s.has_halo_shape ? floatVector(s.halo_weights) : flatbuffers::Offset<flatbuffers::Vector<float>>{};
    const auto osStrength = floatVector(s.halo_strength_rgb);
    const auto osMtfSecondary = s.has_mtf_two_scale ? floatVector(s.mtf_secondary_sigma_mm) : flatbuffers::Offset<flatbuffers::Vector<float>>{};
    const auto osMtfShare = s.has_mtf_two_scale ? floatVector(s.mtf_primary_share) : flatbuffers::Offset<flatbuffers::Vector<float>>{};
    const auto osTurbNear = !s.turb_near_sigma_mm.empty() ? floatVector(s.turb_near_sigma_mm) : flatbuffers::Offset<flatbuffers::Vector<float>>{};
    const auto osTurbWide = !s.turb_wide_sigma_mm.empty() ? floatVector(s.turb_wide_sigma_mm) : flatbuffers::Offset<flatbuffers::Vector<float>>{};
    const auto osTurbShare = !s.turb_near_share.empty() ? floatVector(s.turb_near_share) : flatbuffers::Offset<flatbuffers::Vector<float>>{};
    const auto osTurbStrength = !s.turb_strength_rgb.empty() ? floatVector(s.turb_strength_rgb) : flatbuffers::Offset<flatbuffers::Vector<float>>{};
    const auto osHaloMat = s.has_halo_return_matrix ? floatVector(s.halo_return_matrix_3x3) : flatbuffers::Offset<flatbuffers::Vector<float>>{};
    const auto osHaloStack = !s.halo_stack_params.empty() ? floatVector(s.halo_stack_params) : flatbuffers::Offset<flatbuffers::Vector<float>>{};
    const auto opticalStack = CreateOpticalStack(fbb, osId, osDepths, osMtf, osComps, osWeights, osStrength,
                                                 osMtfSecondary, osMtfShare,
                                                 osTurbNear, osTurbWide, osTurbShare, osTurbStrength, osHaloMat,
                                                 s.backing_kind, osHaloStack);

    // Sensitometry
    std::vector<flatbuffers::Offset<DevelopmentCondition>> condOffs;
    condOffs.reserve(s.conditions.size());
    for (const ConditionOut& cond : s.conditions) {
        std::vector<flatbuffers::Offset<CharacteristicCurve>> curveOffs;
        curveOffs.reserve(cond.curves.size());
        auto serializeCurve = [&](const CurveOut& curve) {
            std::vector<flatbuffers::Offset<CurvePoint>> pts;
            pts.reserve(curve.log_h.size());
            for (size_t i = 0; i < curve.log_h.size(); ++i) {
                pts.push_back(CreateCurvePoint(fbb, toFloat(curve.log_h[i]), toFloat(curve.density[i])));
            }
            const auto ptsVec = fbb.CreateVector(pts);
            return CreateCharacteristicCurve(fbb, curve.layer, curve.basis, ptsVec);
        };
        for (const CurveOut& curve : cond.curves) {
            curveOffs.push_back(serializeCurve(curve));
        }
        const auto curvesVec = fbb.CreateVector(curveOffs);
        flatbuffers::Offset<flatbuffers::Vector<float>> dirVec, kappaVec, gammaVec;
        if (cond.has_dir) {
            dirVec   = floatVector(cond.dir_matrix);
            kappaVec = floatVector(cond.dir_kappa);
            gammaVec = floatVector(cond.dir_gamma);
        }
        flatbuffers::Offset<flatbuffers::Vector<flatbuffers::Offset<CharacteristicCurve>>> donorCurvesVec;
        if (!cond.donor_curves.empty()) {
            std::vector<flatbuffers::Offset<CharacteristicCurve>> dcOffs;
            dcOffs.reserve(cond.donor_curves.size());
            for (const CurveOut& dc : cond.donor_curves) dcOffs.push_back(serializeCurve(dc));
            donorCurvesVec = fbb.CreateVector(dcOffs);
        }
        const auto grainLwVec = cond.grain_layer_weights_override.size() == 3
            ? floatVector(cond.grain_layer_weights_override)
            : flatbuffers::Offset<flatbuffers::Vector<float>>{};
        condOffs.push_back(CreateDevelopmentCondition(
            fbb, toFloat(cond.stops), curvesVec, dirVec,
            cond.has_adjacency ? toFloat(cond.adjacency_radius_mm) : 0.0f, kappaVec, gammaVec,
            toFloat(cond.adjacency_strength), donorCurvesVec,
            toFloat(cond.grain_strength_override),
            toFloat(cond.grain_size_mm_override),
            toFloat(cond.grain_fog_density_override),
            grainLwVec,
            toFloat(cond.adjacency_strength_override)));
    }
    flatbuffers::Offset<flatbuffers::Vector<flatbuffers::Offset<DonorLayer>>> donorsVec;
    if (!s.donor_layers.empty()) {
        std::vector<flatbuffers::Offset<DonorLayer>> dOffs;
        dOffs.reserve(s.donor_layers.size());
        for (const DonorOut& d : s.donor_layers) {
            const auto dName  = fbb.CreateString(d.name);
            const auto dSens  = spectralCurve(d.sensitivity);
            const auto dInhib = floatVector(d.inhibition);
            std::vector<flatbuffers::Offset<CurvePoint>> pts;
            pts.reserve(d.curve.log_h.size());
            for (size_t i = 0; i < d.curve.log_h.size(); ++i) {
                pts.push_back(CreateCurvePoint(fbb, toFloat(d.curve.log_h[i]), toFloat(d.curve.density[i])));
            }
            const auto dCurve = CreateCharacteristicCurve(fbb, d.curve.layer, d.curve.basis, fbb.CreateVector(pts));
            dOffs.push_back(CreateDonorLayer(fbb, dName, dSens, dInhib, toFloat(d.release_kappa), toFloat(d.release_gamma), dCurve));
        }
        donorsVec = fbb.CreateVector(dOffs);
    }
    const auto snId    = fbb.CreateString(sensId);
    const auto snSens  = spectralCurves(s.spectral_sensitivities);
    const auto snConds = fbb.CreateVector(condOffs);
    const auto sensitometry = CreateSensitometry(fbb, snId, toFloat(s.iso), toFloat(s.reference_kelvin), snSens, snConds,
                                                 1.0f, 1.0f, donorsVec);

    // Granularity
    const auto grId      = fbb.CreateString(grainId);
    const auto grWeights = floatVector(s.layer_weights);
    const auto grProfile = floatVector(s.grain.density_profile);
    const auto grShares  = floatVector(s.grain.crystal_sublayer_shares);
    const auto granularity = CreateGranularity(
        fbb, grId, toFloat(s.rms_at_d1), toFloat(s.clump_radius_mm),
        s.has_mottle ? toFloat(s.mottle_share) : 0.0f,
        s.has_mottle ? toFloat(s.mottle_radius_ratio) : 4.0f,
        toFloat(s.luma_corr_share), grWeights, 0,
        static_cast<uint8_t>(s.grain.density_law), toFloat(s.grain.fog_density), grProfile,
        toFloat(s.grain.reversal_exponent), toFloat(s.grain.reversal_shoulder),
        toFloat(s.grain.crystal_radius_span), grShares, toFloat(s.grain.crystal_coating_scale),
        s.grain.read_basis);

    // FilmStockRecipe
    const auto fsId      = fbb.CreateString(s.id);
    const auto fsName    = fbb.CreateString(s.display_name);
    const auto fsDyes    = fbb.CreateString(dyesId);
    const auto fsBase    = fbb.CreateString(baseId);
    const auto fsOpt     = fbb.CreateString(optId);
    const auto fsSens    = fbb.CreateString(sensId);
    const auto fsGrain   = fbb.CreateString(grainId);
    const auto filmStock = CreateFilmStockRecipe(fbb, fsId, fsName, fsDyes, fsBase, fsOpt, fsSens, fsGrain,
                                                 toFloat(s.gauge_w), toFloat(s.gauge_h));

    const auto dyeSets  = fbb.CreateVector(&dyeSet, 1);
    const auto bases    = fbb.CreateVector(&baseSupport, 1);
    const auto optics   = fbb.CreateVector(&opticalStack, 1);
    const auto sensList = fbb.CreateVector(&sensitometry, 1);
    const auto grains   = fbb.CreateVector(&granularity, 1);
    const auto stocks   = fbb.CreateVector(&filmStock, 1);
    const auto root = CreateAssetPack(fbb, 1u, dyeSets, bases, optics, sensList, grains, stocks);
    FinishAssetPackBuffer(fbb, root);
    return std::vector<uint8_t>(fbb.GetBufferPointer(), fbb.GetBufferPointer() + fbb.GetSize());
}

bool isCleanStockId(std::string_view id) noexcept {
    if (id.empty() || id.size() > 160) return false;
    for (char ch : id) {
        const unsigned char c = static_cast<unsigned char>(ch);
        if (c < 0x20u || c == 0x7Fu) return false;
    }
    return true;
}

} // namespace

StockJsonField classifyStockJsonField(std::string_view key) noexcept {
    return classify(kStockFields, key);
}

StockJsonImportResult importFilmStockJson(std::string_view json_utf8, std::string_view id_override) {
    StockJsonImportResult result;
    if (json_utf8.empty()) {
        result.error = "the stock document is empty";
        return result;
    }
    if (json_utf8.size() > kMaxStockJsonBytes) {
        result.error = "the stock document is larger than " + std::to_string(kMaxStockJsonBytes) + " bytes";
        return result;
    }
    if (!id_override.empty() && !isCleanStockId(id_override)) {
        result.error = "the stock id must be 1 to 160 bytes with no control characters";
        return result;
    }

    JsonValue doc;
    std::string parseError;
    if (!JsonValue::parse(json_utf8, doc, parseError)) {
        result.error = parseError;
        return result;
    }

    Ctx ctx;
    ctx.warnings = &result.warnings;
    ctx.ignored  = &result.ignored_fields;
    StockOut stock;
    const bool imported = importFilmStock(ctx, doc, id_override, stock, result.source_id);
    if (!imported || !ctx.ok()) {
        result.error = ctx.ok() ? "the stock document could not be imported" : ctx.error;
        if (!result.source_id.empty()) result.error = "stock '" + result.source_id + "': " + result.error;
        return result;
    }
    if (!isCleanStockId(stock.id)) {
        result.error = "the stock id must be 1 to 160 bytes with no control characters";
        return result;
    }
    result.stock_id   = stock.id;
    result.pack_bytes = serializeStock(stock);
    result.ok         = true;
    return result;
}

} // namespace film::assets
