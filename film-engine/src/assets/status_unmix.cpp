#include "film/assets/status_unmix.hpp"
#include "film/assets/spectral.hpp"

#include <algorithm>
#include <bit>
#include <cmath>
#include <limits>
#include <optional>

namespace film::assets {

namespace {

constexpr double kLn10 = 2.30258509299404568402;

bool solve3x3(const double A[3][3], const double b[3], double x[3]) noexcept {
    double det = A[0][0] * (A[1][1] * A[2][2] - A[1][2] * A[2][1])
               - A[0][1] * (A[1][0] * A[2][2] - A[1][2] * A[2][0])
               + A[0][2] * (A[1][0] * A[2][1] - A[1][1] * A[2][0]);
    if (std::abs(det) < 1e-24) return false;
    double inv = 1.0 / det;
    x[0] = (b[0] * (A[1][1] * A[2][2] - A[1][2] * A[2][1])
          - A[0][1] * (b[1] * A[2][2] - A[1][2] * b[2])
          + A[0][2] * (b[1] * A[2][1] - A[1][1] * b[2])) * inv;
    x[1] = (A[0][0] * (b[1] * A[2][2] - A[1][2] * b[2])
          - b[0] * (A[1][0] * A[2][2] - A[1][2] * A[2][0])
          + A[0][2] * (A[1][0] * b[2] - b[1] * A[2][0])) * inv;
    x[2] = (A[0][0] * (A[1][1] * b[2] - b[1] * A[2][1])
          - A[0][1] * (A[1][0] * b[2] - b[1] * A[2][0])
          + b[0] * (A[1][0] * A[2][1] - A[1][1] * A[2][0])) * inv;
    return true;
}

// Active-set constrained 3-variable quadratic subproblem:
//   min_{x >= 0}  0.5 * || J * x - rhs ||^2 + 0.5 * reg * || x - cur ||^2
// Checks unconstrained solution first; if any component < 0, evaluates all 7 non-empty active faces/edges/origin.
std::array<double, 3> solveConstrainedLS(const std::array<std::array<double, 3>, 3>& J,
                                         const std::array<double, 3>& rhs,
                                         const std::array<double, 3>& cur,
                                         double reg,
                                         bool allow_negative) noexcept
{
    double N[3][3] = {};
    double g[3]    = {};
    for (int r = 0; r < 3; ++r) {
        for (int c = 0; c < 3; ++c) {
            double s = 0.0;
            for (int k = 0; k < 3; ++k) s += J[k][r] * J[k][c];
            N[r][c] = s + ((r == c) ? reg : 0.0);
        }
        double sr = 0.0;
        for (int k = 0; k < 3; ++k) sr += J[k][r] * rhs[k];
        g[r] = sr + reg * cur[r];
    }

    auto evalObj = [&](const std::array<double, 3>& x) {
        double e = 0.0;
        for (int k = 0; k < 3; ++k) {
            double r = J[k][0] * x[0] + J[k][1] * x[1] + J[k][2] * x[2] - rhs[k];
            e += r * r;
        }
        for (int c = 0; c < 3; ++c) {
            double dc = x[c] - cur[c];
            e += reg * dc * dc;
        }
        return e;
    };

    double full[3] = {};
    if (solve3x3(N, g, full)) {
        if (allow_negative || (full[0] >= 0.0 && full[1] >= 0.0 && full[2] >= 0.0)) {
            return {full[0], full[1], full[2]};
        }
    }

    // Active-set enumeration over all 7 boundary faces/edges/origin (mask bit i == 1 means variable i is free >= 0)
    std::array<double, 3> best = {0.0, 0.0, 0.0};
    double bestObj = evalObj(best);

    for (int mask = 1; mask < 7; ++mask) {
        int freeIdx[3];
        int nf = 0;
        for (int i = 0; i < 3; ++i)
            if (mask & (1 << i)) freeIdx[nf++] = i;

        std::array<double, 3> cand = {0.0, 0.0, 0.0};
        bool ok = false;
        if (nf == 1) {
            int i = freeIdx[0];
            if (N[i][i] > 1e-24) {
                cand[i] = g[i] / N[i][i];
                ok = (cand[i] >= 0.0);
            }
        } else if (nf == 2) {
            int i = freeIdx[0], j = freeIdx[1];
            double det = N[i][i] * N[j][j] - N[i][j] * N[j][i];
            if (std::abs(det) > 1e-24) {
                cand[i] = ( N[j][j] * g[i] - N[i][j] * g[j]) / det;
                cand[j] = (-N[j][i] * g[i] + N[i][i] * g[j]) / det;
                ok = (cand[i] >= 0.0 && cand[j] >= 0.0);
            }
        }
        if (ok) {
            double obj = evalObj(cand);
            if (obj < bestObj) {
                bestObj = obj;
                best = cand;
            }
        }
    }
    return best;
}

// exp(x) for |x| < 700, within a couple of units in the last place. It has no branches or library calls, so a
// loop over wavelength bands compiles to vector code; the unmix tables evaluate it hundreds of millions of times.
inline double expInRange(double x) noexcept
{
    constexpr double kShift = 6755399441055744.0;  // 1.5 * 2^52: adding it leaves the rounded integer in the low bits
    const double shifted = x * 1.4426950408889634 + kShift;
    const double n = shifted - kShift;
    const double r = (x - n * 6.93147180369123816490e-01) - n * 1.90821492927058770002e-10;
    double p = 1.0 / 6227020800.0;
    p = p * r + 1.0 / 479001600.0;
    p = p * r + 1.0 / 39916800.0;
    p = p * r + 1.0 / 3628800.0;
    p = p * r + 1.0 / 362880.0;
    p = p * r + 1.0 / 40320.0;
    p = p * r + 1.0 / 5040.0;
    p = p * r + 1.0 / 720.0;
    p = p * r + 1.0 / 120.0;
    p = p * r + 1.0 / 24.0;
    p = p * r + 1.0 / 6.0;
    p = p * r + 0.5;
    p = p * r + 1.0;
    p = p * r + 1.0;
    return p * std::bit_cast<double>((std::bit_cast<uint64_t>(shifted) + 1023u) << 52);
}

inline double addLanes(const double (&v)[4]) noexcept { return (v[0] + v[1]) + (v[2] + v[3]); }

} // namespace

BaseAwareDyeUnmixer::BaseAwareDyeUnmixer(const std::array<Spectrum81, 3>& unit_dyes,
                                         const Spectrum81& base_mask,
                                         const std::array<Spectrum81, 3>& filter_weights)
{
    for (size_t i = 0; i < core::kSpectralBands; ++i) {
        base_[i] = static_cast<double>(base_mask[i]);
        base_t_[i] = std::exp(-base_[i] * kLn10);
        for (int c = 0; c < 3; ++c) {
            dyes_[c][i] = static_cast<double>(unit_dyes[c][i]);
        }
    }
    has_negative_weights_ = false;
    for (int c = 0; c < 3; ++c) {
        double sum = 0.0;
        for (size_t i = 0; i < core::kSpectralBands; ++i) sum += static_cast<double>(filter_weights[c][i]);
        double inv = (std::abs(sum) > 1e-18) ? (1.0 / sum) : 0.0;
        for (size_t i = 0; i < core::kSpectralBands; ++i) {
            weights_[c][i] = static_cast<double>(filter_weights[c][i]) * inv;
            if (weights_[c][i] < -1e-12) has_negative_weights_ = true;
        }
    }
    active_count_ = 0;
    for (size_t i = 0; i < core::kSpectralBands; ++i) {
        if (std::abs(weights_[0][i]) > 1e-12 || std::abs(weights_[1][i]) > 1e-12 || std::abs(weights_[2][i]) > 1e-12) {
            active_bands_[active_count_++] = static_cast<uint8_t>(i);
        }
    }
    for (size_t k = 0; k < active_count_; ++k) {
        const size_t i = active_bands_[k];
        lane_base_t_[k] = base_t_[i];
        for (int c = 0; c < 3; ++c) {
            lane_dye_[c][k] = dyes_[c][i];
            lane_weight_[c][k] = weights_[c][i];
        }
    }
    for (int c = 0; c < 3 && active_count_ > 0; ++c) {
        const auto [lo, hi] = std::minmax_element(lane_dye_[c].begin(), lane_dye_[c].begin() + active_count_);
        dye_range_[c] = *hi - *lo;
    }
    base_integral_d_ = forwardGrossDensity({0.0, 0.0, 0.0});
}

BaseAwareDyeUnmixer::Curvature BaseAwareDyeUnmixer::curvature(
    const Lanes& t, const std::array<std::array<double, 3>, 3>& jac) const noexcept
{
    const size_t count = laneCount();
    const double* e0 = lane_dye_[0].data();
    const double* e1 = lane_dye_[1].data();
    const double* e2 = lane_dye_[2].data();
    Curvature out;
    for (int c = 0; c < 3; ++c) {
        const double* w = lane_weight_[c].data();
        double sum[kLaneWidth] = {}, all[kLaneWidth] = {}, m[6][kLaneWidth] = {};
        for (size_t k = 0; k < count; k += kLaneWidth) {
            for (size_t l = 0; l < kLaneWidth; ++l) {
                const double wt = w[k + l] * t[k + l];
                const double a = wt * e0[k + l], b = wt * e1[k + l], y = wt * e2[k + l];
                sum[l] += wt;
                all[l] += std::abs(wt);
                m[0][l] += a * e0[k + l];
                m[1][l] += b * e1[k + l];
                m[2][l] += y * e2[k + l];
                m[3][l] += a * e1[k + l];
                m[4][l] += a * e2[k + l];
                m[5][l] += b * e2[k + l];
            }
        }
        const double inv = 1.0 / std::max(addLanes(sum), 1e-30);
        if (has_negative_weights_) out.cancel[c] = std::max(1.0, addLanes(all) * inv);
        const auto& g = jac[c];
        const double square[6] = {g[0] * g[0], g[1] * g[1], g[2] * g[2], g[0] * g[1], g[0] * g[2], g[1] * g[2]};
        for (int k = 0; k < 6; ++k) out.second[c][k] = -kLn10 * (addLanes(m[k]) * inv - square[k]);
    }
    return out;
}

bool BaseAwareDyeUnmixer::cannotImprove(const std::array<double, 3>& from,
                                        const std::array<double, 3>& to,
                                        const std::array<std::array<double, 3>, 3>& jac,
                                        const std::array<double, 3>& res,
                                        const Curvature* curve,
                                        double err2) const noexcept
{
    // Weigh each band by the light a channel reads through it. Along a step, the channel's density has second
    // derivative -ln10 times the variance of (eps . step), and third derivative ln10^2 times its third central moment.
    // Over values within a range r, with weights of one sign, those are at most r^2 / 4 and r^3 / (6 sqrt 3). With
    // signed weights that cancel by k, |mean| <= k r/2 about the middle of the range and so on for the powers, so the
    // third moment is at most (k + 3 k^2 + 2 k^3) r^3 / 8.
    const std::array<double, 3> s = {to[0] - from[0], to[1] - from[1], to[2] - from[2]};
    const double range = std::abs(s[0]) * dye_range_[0] + std::abs(s[1]) * dye_range_[1] + std::abs(s[2]) * dye_range_[2];
    if (!curve && has_negative_weights_) return false;

    // Between the two ends no band's light changes against another's by more than this factor.
    const double grown = has_negative_weights_ ? std::exp(kLn10 * range) : 1.0;
    double model2 = 0.0, off2 = 0.0, most = 1.0;
    for (int c = 0; c < 3; ++c) {
        double v = res[c] + jac[c][0] * s[0] + jac[c][1] * s[1] + jac[c][2] * s[2];
        double off = kLn10 / 8.0 * range * range;
        if (curve) {
            const auto& h = curve->second[c];
            v += 0.5 * (h[0] * s[0] * s[0] + h[1] * s[1] * s[1] + h[2] * s[2] * s[2])
               + h[3] * s[0] * s[1] + h[4] * s[0] * s[2] + h[5] * s[1] * s[2];
            double moment = 0.09622504486493764;
            if (has_negative_weights_) {
                const double left = 1.0 - curve->cancel[c] * (grown - 1.0);
                if (!(left > 0.0)) return false;
                const double k = curve->cancel[c] * grown / left;
                moment = (k + 3.0 * k * k + 2.0 * k * k * k) / 8.0;
                most = std::max(most, k);
            }
            off = kLn10 * kLn10 / 6.0 * moment * range * range * range;
        }
        model2 += v * v;
        off2 += off * off;
    }
    // The margin covers the rounding of both sides.
    return std::sqrt(model2) - std::sqrt(off2) > std::sqrt(err2) * (1.0 + 1e-12) + 1e-13 * most * most;
}

BaseAwareDyeUnmixer BaseAwareDyeUnmixer::forBasis(const std::array<Spectrum81, 3>& unit_dyes,
                                                  const Spectrum81& base_mask,
                                                  IntegralBasis basis)
{
    if (basis == IntegralBasis::StatusA) {
        return BaseAwareDyeUnmixer(unit_dyes, base_mask, isoStatusAWeights());
    }
    if (basis == IntegralBasis::VisualDiffuse) {
        const auto& v = visualDiffuseWeights();
        return BaseAwareDyeUnmixer(unit_dyes, base_mask, {v, v, v});
    }
    return BaseAwareDyeUnmixer(unit_dyes, base_mask, isoStatusMWeights());
}

void BaseAwareDyeUnmixer::transmittances(const std::array<double, 3>& d, Lanes& out_t) const noexcept
{
    const size_t count = laneCount();
    const double s0 = -kLn10 * d[0], s1 = -kLn10 * d[1], s2 = -kLn10 * d[2];
    const double* e0 = lane_dye_[0].data();
    const double* e1 = lane_dye_[1].data();
    const double* e2 = lane_dye_[2].data();
    const double* base = lane_base_t_.data();
    double* out = out_t.data();
    for (size_t k = 0; k < count; ++k) {
        double x = s0 * e0[k] + s1 * e1[k] + s2 * e2[k];
        x = x < -80.0 ? -80.0 : x;
        x = x > 40.0 ? 40.0 : x;
        out[k] = base[k] * expInRange(x);
    }
}

bool BaseAwareDyeUnmixer::evalWithJacobian(const Lanes& t,
                                           std::array<double, 3>& out_gross_d,
                                           std::array<std::array<double, 3>, 3>& out_jac) const noexcept
{
    const size_t count = laneCount();
    bool valid = true;
    for (int c = 0; c < 3; ++c) {
        const double* w = lane_weight_[c].data();
        double sum[kLaneWidth] = {};
        double num[3][kLaneWidth] = {};
        for (size_t k = 0; k < count; k += kLaneWidth) {
            for (size_t l = 0; l < kLaneWidth; ++l) {
                const double wt = w[k + l] * t[k + l];
                sum[l] += wt;
                num[0][l] += wt * lane_dye_[0][k + l];
                num[1][l] += wt * lane_dye_[1][k + l];
                num[2][l] += wt * lane_dye_[2][k + l];
            }
        }
        const double total = addLanes(sum);
        if (!(total > 1e-12) || !std::isfinite(total)) valid = false;
        double s = std::max(total, 1e-30);
        out_gross_d[c] = -std::log10(s);
        double invS = 1.0 / s;
        for (int k = 0; k < 3; ++k) {
            // Exact derivative (valid for signed filter weights whenever sum[c] > 0):
            // d/dd_k [ -log10(sum W_c * 10^(-D_base - sum d_m eps_m)) ] = (sum W_c T eps_k) / (sum W_c T)
            out_jac[c][k] = addLanes(num[k]) * invS;
        }
    }
    return valid;
}

bool BaseAwareDyeUnmixer::evalForwardGrossDensity(const std::array<double, 3>& net_d,
                                                  std::array<double, 3>& out_gross_d) const noexcept
{
    Lanes t;
    return evalForwardGrossDensity(net_d, out_gross_d, t);
}

bool BaseAwareDyeUnmixer::evalForwardGrossDensity(const std::array<double, 3>& net_d,
                                                  std::array<double, 3>& out_gross_d,
                                                  Lanes& t) const noexcept
{
    transmittances(net_d, t);
    const size_t count = laneCount();
    bool valid = true;
    for (int c = 0; c < 3; ++c) {
        const double* w = lane_weight_[c].data();
        double sum[kLaneWidth] = {};
        for (size_t k = 0; k < count; k += kLaneWidth) {
            for (size_t l = 0; l < kLaneWidth; ++l) sum[l] += w[k + l] * t[k + l];
        }
        const double total = addLanes(sum);
        if (!(total > 1e-12) || !std::isfinite(total)) valid = false;
        out_gross_d[c] = -std::log10(std::max(total, 1e-30));
    }
    return valid;
}

std::array<double, 3> BaseAwareDyeUnmixer::forwardGrossDensity(const std::array<double, 3>& net_d) const noexcept {
    std::array<double, 3> g{};
    evalForwardGrossDensity(net_d, g);
    return g;
}

std::array<double, 3> BaseAwareDyeUnmixer::forwardNetDensity(const std::array<double, 3>& net_d) const noexcept {
    auto g = forwardGrossDensity(net_d);
    return { g[0] - base_integral_d_[0], g[1] - base_integral_d_[1], g[2] - base_integral_d_[2] };
}

UnmixResult BaseAwareDyeUnmixer::unmixNetDensity(const std::array<double, 3>& target_net_integral_d,
                                                 bool allow_negative_d,
                                                 const std::array<double, 3>* initial_guess,
                                                 double tol) const noexcept
{
    std::array<double, 3> target_gross = {
        base_integral_d_[0] + target_net_integral_d[0],
        base_integral_d_[1] + target_net_integral_d[1],
        base_integral_d_[2] + target_net_integral_d[2]
    };
    return unmixGrossDensity(target_gross, allow_negative_d, initial_guess, tol);
}

UnmixResult BaseAwareDyeUnmixer::unmixNetDensityBounded(const std::array<double, 3>& target_net_integral_d,
                                                        double min_d,
                                                        double max_d,
                                                        const std::array<double, 3>* initial_guess,
                                                        double tol) const noexcept
{
    std::array<double, 3> target_gross = {
        base_integral_d_[0] + target_net_integral_d[0],
        base_integral_d_[1] + target_net_integral_d[1],
        base_integral_d_[2] + target_net_integral_d[2]
    };
    std::array<double, 3> d = {0.0, 0.0, 0.0};
    if (initial_guess) {
        for (int c = 0; c < 3; ++c) {
            double v = (*initial_guess)[c];
            d[c] = std::isfinite(v) ? std::clamp(v, min_d, max_d) : 0.0;
        }
    }
    std::array<double, 3> cur_d{};
    Lanes light, trialLight;
    if (!evalForwardGrossDensity(d, cur_d, light)) {
        // Clear base (0,0,0) always transmits positive light; start there if guess landed in a signed negative lobe.
        d = {0.0, 0.0, 0.0};
        evalForwardGrossDensity(d, cur_d, light);
    }

    std::array<std::array<double, 3>, 3> J{};
    const double kTol = std::max(tol, 1e-12);
    const double kStepTol = std::max(kTol * 0.1, 1e-11);
    double reg = 1e-9;
    int iter = 0;

    for (; iter < 40; ++iter) {
        if (!evalWithJacobian(light, cur_d, J)) {
            break;
        }
        std::array<double, 3> res = {
            cur_d[0] - target_gross[0],
            cur_d[1] - target_gross[1],
            cur_d[2] - target_gross[2]
        };
        double maxRes = std::max({std::abs(res[0]), std::abs(res[1]), std::abs(res[2])});
        if (maxRes < kTol) {
            return {d, maxRes, iter};
        }
        std::optional<Curvature> curve;
        double curErr2 = res[0] * res[0] + res[1] * res[1] + res[2] * res[2];

        // Normal equations (J^T J + reg * I) step = -J^T res with adaptive Levenberg-Marquardt damping.
        double JTJ[3][3] = {};
        double negJTr[3] = {};
        for (int r = 0; r < 3; ++r) {
            for (int c = 0; c < 3; ++c) {
                double s = 0.0;
                for (int k = 0; k < 3; ++k) s += J[k][r] * J[k][c];
                JTJ[r][c] = s;
            }
            double sr = 0.0;
            for (int k = 0; k < 3; ++k) sr -= J[k][r] * res[k];
            negJTr[r] = sr;
        }

        bool accepted = false;
        for (int lm = 0; lm < 6 && !accepted; ++lm) {
            double N[3][3] = {};
            for (int r = 0; r < 3; ++r)
                for (int c = 0; c < 3; ++c)
                    N[r][c] = JTJ[r][c] + ((r == c) ? reg : 0.0);
            double step[3] = {};
            if (!solve3x3(N, negJTr, step)) {
                reg = std::min(reg * 10.0, 1.0);
                continue;
            }
            double alpha = 1.0;
            for (int ls = 0; ls < 12; ++ls) {
                std::array<double, 3> trial = {
                    std::clamp(d[0] + alpha * step[0], min_d, max_d),
                    std::clamp(d[1] + alpha * step[1], min_d, max_d),
                    std::clamp(d[2] + alpha * step[2], min_d, max_d)
                };
                double move = std::max({std::abs(trial[0] - d[0]), std::abs(trial[1] - d[1]), std::abs(trial[2] - d[2])});
                if (move < kStepTol) break;
                bool skip = cannotImprove(d, trial, J, res, curve ? &*curve : nullptr, curErr2);
                if (!skip && !curve && (ls > 0 || lm > 0)) {
                    // One step has been turned down, so more are likely to be: the curvature costs as much as one.
                    curve = curvature(light, J);
                    skip = cannotImprove(d, trial, J, res, &*curve, curErr2);
                }
                if (skip) {
                    alpha *= 0.5;
                    continue;
                }
                std::array<double, 3> td{};
                if (evalForwardGrossDensity(trial, td, trialLight)) {
                    double r0 = td[0] - target_gross[0];
                    double r1 = td[1] - target_gross[1];
                    double r2 = td[2] - target_gross[2];
                    double err2 = r0 * r0 + r1 * r1 + r2 * r2;
                    if (err2 < curErr2) {
                        d = trial;
                        light = trialLight;
                        reg = std::max(reg * 0.25, 1e-10);
                        accepted = true;
                        break;
                    }
                }
                alpha *= 0.5;
            }
            if (!accepted) {
                reg = std::min(reg * 10.0, 1.0);
            }
        }
        if (!accepted) break;
    }

    std::array<double, 3> final_d{};
    evalForwardGrossDensity(d, final_d);
    double maxRes = std::max({
        std::abs(final_d[0] - target_gross[0]),
        std::abs(final_d[1] - target_gross[1]),
        std::abs(final_d[2] - target_gross[2])
    });
    return {d, maxRes, iter};
}

UnmixResult BaseAwareDyeUnmixer::unmixGrossDensity(const std::array<double, 3>& target_gross_integral_d,
                                                   bool allow_negative_d,
                                                   const std::array<double, 3>* initial_guess,
                                                   double tol) const noexcept
{
    std::array<double, 3> d = {0.0, 0.0, 0.0};
    if (initial_guess) {
        for (int c = 0; c < 3; ++c) {
            d[c] = allow_negative_d ? (*initial_guess)[c] : std::max((*initial_guess)[c], 0.0);
        }
    }
    std::array<double, 3> cur_d{};
    Lanes light;
    std::array<std::array<double, 3>, 3> J{};
    int iter = 0;
    const double kTol = std::max(tol, 1e-12);
    const double kStepTol = std::max(kTol * 0.1, 1e-11);
    constexpr double kReg = 1e-10;

    for (; iter < 40; ++iter) {
        transmittances(d, light);
        evalWithJacobian(light, cur_d, J);
        std::array<double, 3> res = {
            cur_d[0] - target_gross_integral_d[0],
            cur_d[1] - target_gross_integral_d[1],
            cur_d[2] - target_gross_integral_d[2]
        };
        double maxRes = std::max({std::abs(res[0]), std::abs(res[1]), std::abs(res[2])});
        if (maxRes < kTol) {
            return {d, maxRes, iter};
        }

        // Linearized target: J * x_next ~= J * d - res
        std::array<double, 3> rhs = {
            J[0][0] * d[0] + J[0][1] * d[1] + J[0][2] * d[2] - res[0],
            J[1][0] * d[0] + J[1][1] * d[1] + J[1][2] * d[2] - res[1],
            J[2][0] * d[0] + J[2][1] * d[1] + J[2][2] * d[2] - res[2]
        };
        auto cand = solveConstrainedLS(J, rhs, d, kReg, allow_negative_d);
        std::array<double, 3> step = { cand[0] - d[0], cand[1] - d[1], cand[2] - d[2] };
        double maxStep = std::max({std::abs(step[0]), std::abs(step[1]), std::abs(step[2])});
        if (maxStep < kStepTol) {
            return {d, maxRes, iter};
        }

        double curErr2 = res[0] * res[0] + res[1] * res[1] + res[2] * res[2];
        double alpha = 1.0;
        bool accepted = false;
        for (int ls = 0; ls < 16; ++ls) {
            std::array<double, 3> trial = { d[0] + alpha * step[0], d[1] + alpha * step[1], d[2] + alpha * step[2] };
            auto td = forwardGrossDensity(trial);
            double r0 = td[0] - target_gross_integral_d[0];
            double r1 = td[1] - target_gross_integral_d[1];
            double r2 = td[2] - target_gross_integral_d[2];
            double err2 = r0 * r0 + r1 * r1 + r2 * r2;
            if (err2 < curErr2) {
                d = trial;
                accepted = true;
                break;
            }
            alpha *= 0.5;
        }
        if (!accepted) break;
    }

    auto final_d = forwardGrossDensity(d);
    double maxRes = std::max({
        std::abs(final_d[0] - target_gross_integral_d[0]),
        std::abs(final_d[1] - target_gross_integral_d[1]),
        std::abs(final_d[2] - target_gross_integral_d[2])
    });
    return {d, maxRes, iter};
}

double unmixMonoVisualDensity(const Spectrum81& unit_silver,
                              const Spectrum81& base_mask,
                              double target_net_visual_d) noexcept
{
    if (target_net_visual_d <= 0.0) return 0.0;
    const auto& W = visualDiffuseWeights();
    auto evalGross = [&](double d) {
        double s = 0.0;
        for (size_t i = 0; i < core::kSpectralBands; ++i) {
            double total_d = static_cast<double>(base_mask[i]) + d * static_cast<double>(unit_silver[i]);
            s += static_cast<double>(W[i]) * std::exp(-total_d * kLn10);
        }
        return -std::log10(std::max(s, 1e-30));
    };
    double targetGross = evalGross(0.0) + target_net_visual_d;
    double d = target_net_visual_d;
    for (int iter = 0; iter < 30; ++iter) {
        double s = 0.0, num = 0.0;
        for (size_t i = 0; i < core::kSpectralBands; ++i) {
            double total_d = static_cast<double>(base_mask[i]) + d * static_cast<double>(unit_silver[i]);
            double wt = static_cast<double>(W[i]) * std::exp(-total_d * kLn10);
            s += wt;
            num += wt * static_cast<double>(unit_silver[i]);
        }
        double cur = -std::log10(std::max(s, 1e-30));
        double res = cur - targetGross;
        if (std::abs(res) < 1e-11) break;
        double slope = num / std::max(s, 1e-30);
        if (slope < 1e-12) break;
        d = std::max(0.0, d - res / slope);
    }
    return d;
}

DigitalReferenceUnmixer::DigitalReferenceUnmixer(const std::array<Spectrum81, 3>& paper_sensitivity) {
    const auto& dyes  = digitalReferenceKodakNegativeDyes();
    const auto& light = digitalReferenceIlluminant();

    std::array<double, 3> totals{0.0, 0.0, 0.0};
    for (size_t i = 0; i < core::kSpectralBands; ++i) {
        for (size_t b = 0; b < 3; ++b) {
            double w = static_cast<double>(light[i]) * static_cast<double>(paper_sensitivity[b][i]);
            band_[i][b] = static_cast<float>(w);
            totals[b] += w;
        }
        for (size_t c = 0; c < 3; ++c) {
            dye_[i][c] = dyes[c][i];
        }
    }
    active_count_ = 0;
    for (size_t i = 0; i < core::kSpectralBands; ++i) {
        for (size_t b = 0; b < 3; ++b) {
            band_[i][b] = static_cast<float>(static_cast<double>(band_[i][b]) / std::max(totals[b], 1e-12));
        }
        if (band_[i][0] > 0.0f || band_[i][1] > 0.0f || band_[i][2] > 0.0f) {
            active_bands_[active_count_++] = static_cast<uint8_t>(i);
        }
    }

    std::array<std::array<double, 3>, 3> resp{};
    for (size_t b = 0; b < 3; ++b) {
        for (size_t i = 0; i < core::kSpectralBands; ++i) {
            double wb = static_cast<double>(band_[i][b]);
            resp[b][0] += wb * static_cast<double>(dye_[i][0]);
            resp[b][1] += wb * static_cast<double>(dye_[i][1]);
            resp[b][2] += wb * static_cast<double>(dye_[i][2]);
        }
    }
    auto cross3 = [](const std::array<double, 3>& a, const std::array<double, 3>& b) -> std::array<double, 3> {
        return {
            a[1] * b[2] - a[2] * b[1],
            a[2] * b[0] - a[0] * b[2],
            a[0] * b[1] - a[1] * b[0]
        };
    };
    auto a = cross3(resp[1], resp[2]);
    auto b = cross3(resp[2], resp[0]);
    auto c = cross3(resp[0], resp[1]);
    std::array<std::array<double, 3>, 3> rawRows = {{
        {a[0], b[0], c[0]},
        {a[1], b[1], c[1]},
        {a[2], b[2], c[2]}
    }};
    for (size_t r = 0; r < 3; ++r) {
        double sum = rawRows[r][0] + rawRows[r][1] + rawRows[r][2];
        double inv = (std::abs(sum) > 1e-12) ? (1.0 / sum) : 1.0;
        for (size_t k = 0; k < 3; ++k) {
            rows_[r][k] = static_cast<float>(rawRows[r][k] * inv);
        }
    }
}

std::array<float, 3> DigitalReferenceUnmixer::read(const std::array<float, 3>& rel,
                                                   float tol) const noexcept {
    auto linearRead = [&](const std::array<float, 3>& v) -> std::array<float, 3> {
        return {
            rows_[0][0] * v[0] + rows_[0][1] * v[1] + rows_[0][2] * v[2],
            rows_[1][0] * v[0] + rows_[1][1] * v[1] + rows_[1][2] * v[2],
            rows_[2][0] * v[0] + rows_[2][1] * v[1] + rows_[2][2] * v[2]
        };
    };
    if (!std::isfinite(rel[0]) || !std::isfinite(rel[1]) || !std::isfinite(rel[2])) {
        return linearRead(rel);
    }
    const float level = (rel[0] + rel[1] + rel[2]) / 3.0f;
    const std::array<float, 3> chroma = {rel[0] - level, rel[1] - level, rel[2] - level};
    if (std::max({std::abs(chroma[0]), std::abs(chroma[1]), std::abs(chroma[2])}) < 1e-6f) {
        return rel;
    }

    auto clampChroma = [](const std::array<float, 3>& v) -> std::array<float, 3> {
        return {std::clamp(v[0], -6.0f, 6.0f), std::clamp(v[1], -6.0f, 6.0f), std::clamp(v[2], -6.0f, 6.0f)};
    };
    auto dot3 = [](const std::array<float, 3>& a, const std::array<float, 3>& b) noexcept {
        return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
    };
    auto evalLogEnergy = [&](const std::array<float, 3>& u,
                             std::array<float, 3>& outVal,
                             std::array<std::array<float, 3>, 3>& outJac) noexcept {
        double sum[3] = {0.0, 0.0, 0.0};
        double m[3][3] = {};
        const double u0 = u[0], u1 = u[1], u2 = u[2];
        for (size_t k = 0; k < active_count_; ++k) {
            const size_t i = active_bands_[k];
            const double d0 = dye_[i][0], d1 = dye_[i][1], d2 = dye_[i][2];
            const double t = std::exp(-(u0 * d0 + u1 * d1 + u2 * d2) * kLn10);
            const double w0 = static_cast<double>(band_[i][0]) * t;
            const double w1 = static_cast<double>(band_[i][1]) * t;
            const double w2 = static_cast<double>(band_[i][2]) * t;
            sum[0] += w0; m[0][0] += d0 * w0; m[0][1] += d1 * w0; m[0][2] += d2 * w0;
            sum[1] += w1; m[1][0] += d0 * w1; m[1][1] += d1 * w1; m[1][2] += d2 * w1;
            sum[2] += w2; m[2][0] += d0 * w2; m[2][1] += d1 * w2; m[2][2] += d2 * w2;
        }
        for (size_t b = 0; b < 3; ++b) {
            const double sb = std::max(sum[b], 1e-20);
            outVal[b] = static_cast<float>(std::log10(sb));
            const double invSb = -1.0 / sb;
            outJac[b][0] = static_cast<float>(m[b][0] * invSb);
            outJac[b][1] = static_cast<float>(m[b][1] * invSb);
            outJac[b][2] = static_cast<float>(m[b][2] * invSb);
        }
    };
    auto evalLogEnergyOnly = [&](const std::array<float, 3>& u) noexcept -> std::array<float, 3> {
        double sum[3] = {0.0, 0.0, 0.0};
        const double u0 = u[0], u1 = u[1], u2 = u[2];
        for (size_t k = 0; k < active_count_; ++k) {
            const size_t i = active_bands_[k];
            const double t = std::exp(-(u0 * dye_[i][0] + u1 * dye_[i][1] + u2 * dye_[i][2]) * kLn10);
            sum[0] += static_cast<double>(band_[i][0]) * t;
            sum[1] += static_cast<double>(band_[i][1]) * t;
            sum[2] += static_cast<double>(band_[i][2]) * t;
        }
        return {
            static_cast<float>(std::log10(std::max(sum[0], 1e-20))),
            static_cast<float>(std::log10(std::max(sum[1], 1e-20))),
            static_cast<float>(std::log10(std::max(sum[2], 1e-20)))
        };
    };
    auto solveSym3 = [](float n00, float n01, float n02,
                        float n11, float n12, float n22,
                        const std::array<float, 3>& rhs,
                        std::array<float, 3>& out) noexcept -> bool {
        if (n00 <= 1e-10f) return false;
        float f10 = n01 / n00;
        float f20 = n02 / n00;
        float a11 = n11 - f10 * n01;
        float a12 = n12 - f10 * n02;
        float b1  = rhs[1] - f10 * rhs[0];
        if (a11 <= 1e-10f) return false;
        float f21 = a12 / a11;
        float a22 = n22 - f20 * n02 - f21 * a12;
        if (a22 <= 1e-10f) return false;
        float z = (rhs[2] - f20 * rhs[0] - f21 * b1) / a22;
        float y = (b1 - a12 * z) / a11;
        float x = (rhs[0] - n01 * y - n02 * z) / n00;
        out = {x, y, z};
        return true;
    };

    const float kTol = std::max(tol, 2e-7f);
    auto lin = linearRead(chroma);
    std::array<float, 3> u = clampChroma({-lin[0], -lin[1], -lin[2]});
    std::array<float, 3> measured{};
    std::array<std::array<float, 3>, 3> jac{};
    evalLogEnergy(u, measured, jac);

    for (int iter = 0; iter < 8; ++iter) {
        std::array<float, 3> f = {measured[0] - chroma[0], measured[1] - chroma[1], measured[2] - chroma[2]};
        if (std::max({std::abs(f[0]), std::abs(f[1]), std::abs(f[2])}) < kTol) break;
        const std::array<float, 3> c0 = {jac[0][0], jac[1][0], jac[2][0]};
        const std::array<float, 3> c1 = {jac[0][1], jac[1][1], jac[2][1]};
        const std::array<float, 3> c2 = {jac[0][2], jac[1][2], jac[2][2]};
        const std::array<float, 3> rhs = {-dot3(c0, f), -dot3(c1, f), -dot3(c2, f)};
        constexpr float kReg = 1e-7f;
        std::array<float, 3> step{};
        if (!solveSym3(dot3(c0, c0) + kReg, dot3(c0, c1), dot3(c0, c2),
                       dot3(c1, c1) + kReg, dot3(c1, c2), dot3(c2, c2) + kReg,
                       rhs, step)) {
            break;
        }
        if (std::max({std::abs(step[0]), std::abs(step[1]), std::abs(step[2])}) < kTol) break;
        const float err = dot3(f, f);
        float scale = 1.0f;
        bool accepted = false;
        for (int ls = 0; ls < 6; ++ls) {
            std::array<float, 3> cand = clampChroma({u[0] + scale * step[0],
                                                     u[1] + scale * step[1],
                                                     u[2] + scale * step[2]});
            const auto nextVal = evalLogEnergyOnly(cand);
            std::array<float, 3> nextF = {nextVal[0] - chroma[0], nextVal[1] - chroma[1], nextVal[2] - chroma[2]};
            if (dot3(nextF, nextF) < err) {
                u = cand;
                if (std::max({std::abs(nextF[0]), std::abs(nextF[1]), std::abs(nextF[2])}) < kTol || iter == 7) {
                    return {level - u[0], level - u[1], level - u[2]};
                }
                evalLogEnergy(u, measured, jac);
                accepted = true;
                break;
            }
            scale *= 0.5f;
        }
        if (!accepted) break;
    }
    return {level - u[0], level - u[1], level - u[2]};
}

} // namespace film::assets
