#pragma once
// Production Test-Only Pointwise FP64 81-Band Verification Oracle (FilmTestOracle)
// Strictly single-color spectral integration & CIEDE2000 verification ONLY
// (depends ONLY on FilmAssets; zero GPU/image/frame-rendering code).
//
// Mathematical Independence:
//   Positive-spectrum max-entropy spectral upsampling solves the strictly convex 2D dual
//     min_{c in R^2}  Phi(c) = log(sum_i w_i * exp(c . t_i)) - c . t_xy
//   in FP64 using exact Newton with 25-step Armijo backtracking to ||grad Phi||_2 < 1e-12.

#include "film/assets/pack_loader.hpp"
#include "film/assets/spectral.hpp"
#include "film/assets/status_unmix.hpp"
#include "film/core/types.hpp"

#include <algorithm>
#include <array>
#include <cmath>
#include <span>
#include <vector>

namespace film::oracle {

using assets::ResolvedFilmStock;
using assets::ResolvedReflectionPaper;
using assets::ResolvedTransmissionPrint;
using core::DensityLayout;
using core::FilmMaterial;
using core::kSpectralBands;
using core::Spectrum81;

constexpr double kLn10        = 2.30258509299404568402;
constexpr double kLocusMargin = 0.995;

struct Vec3d {
    double x = 0.0;
    double y = 0.0;
    double z = 0.0;

    double operator[](int i) const noexcept { return (i == 0) ? x : ((i == 1) ? y : z); }
    double& operator[](int i) noexcept { return (i == 0) ? x : ((i == 1) ? y : z); }
};

struct CIELab {
    double L = 0.0;
    double a = 0.0;
    double b = 0.0;
};

struct ExposureOracleResult {
    Vec3d  exposure{};
    double xy_residual        = 0.0;
    bool   projected_to_locus = false;
};

struct DevelopedSample {
    std::array<double, 4> net_d{0.0, 0.0, 0.0, 0.0};
    double                xy_residual        = 0.0;
    bool                  projected_to_locus = false;
};

struct TransmissionPrintSample {
    std::array<double, 3> print_log_h{0.0, 0.0, 0.0};
    std::array<double, 4> print_net_d{0.0, 0.0, 0.0, 0.0};
    Vec3d                 xyz_d65{};
    Vec3d                 rec2020{};
};

struct EnlargerExposurePass {
    Spectrum81            lamp_spectrum{};          // Enlarger lamp SPD (normalized internally by caller or absolute)
    Spectrum81            filter_transmittance{};   // Spectral transmittance of VC / dichroic filter (1.0 = unfiltered)
    double                exposure_stops = 0.0;     // Relative log2 exposure time multiplier (2^exposure_stops)
    double                callier_blend  = 0.0;     // 0.0 = diffuse head, 1.0 = specular condenser head
    std::array<double, 3> timing_offset_logh{0.0, 0.0, 0.0}; // Optional per-channel log10 exposure calibration offset
};

struct ReflectionPrintSample {
    std::array<double, 3> paper_net_d{0.0, 0.0, 0.0}; // [C, M, Y] for color or [Silver, 0, 0] for mono
    Spectrum81            reflectance{};
    Vec3d                 xyz_d65{};
    Vec3d                 rec2020{};
};

inline Spectrum81 flatUnitSpectrum() noexcept {
    Spectrum81 s;
    s.fill(1.0f);
    return s;
}

inline Vec3d toVec3d(const std::array<double, 3>& a) noexcept {
    return {a[0], a[1], a[2]};
}

inline std::array<double, 3> toArray3d(Vec3d v) noexcept {
    return {v.x, v.y, v.z};
}

// Compute white point XYZ of an illuminant spectrum on the canonical 81-band grid
inline Vec3d illuminantXYZ(const Spectrum81& ill) noexcept {
    const auto& xBar = assets::cieXBar();
    const auto& yBar = assets::cieYBar();
    const auto& zBar = assets::cieZBar();
    double X = 0.0, Y = 0.0, Z = 0.0;
    for (size_t i = 0; i < kSpectralBands; ++i) {
        double s = static_cast<double>(ill[i]);
        X += s * static_cast<double>(xBar[i]);
        Y += s * static_cast<double>(yBar[i]);
        Z += s * static_cast<double>(zBar[i]);
    }
    return {X, Y, Z};
}

// Independent FP64 positive-spectrum maximum-entropy upsampling from normalized XYZ to 3-channel film exposure
// Normalized against ref_illuminant (defaults to D65 for white-balanced working space inputs, or stock ref K for
// authentic tungsten/daylight illuminant mismatch tests).
inline ExposureOracleResult exactXYZToNormFilmExposure(Vec3d targetXYZ,
                                                       const std::array<Spectrum81, 3>& film_sens,
                                                       const Spectrum81& scene_prior,
                                                       const Spectrum81& ref_illuminant) noexcept
{
    const auto& xBar = assets::cieXBar();
    const auto& yBar = assets::cieYBar();
    const auto& zBar = assets::cieZBar();
    const auto hullEdges = assets::spectralLocusHullEdges();

    Vec3d whiteXYZ = illuminantXYZ(scene_prior);
    double whiteSum = whiteXYZ.x + whiteXYZ.y + whiteXYZ.z;
    if (whiteSum <= 1e-12) return {{0.0, 0.0, 0.0}, 0.0, false};
    double wx = whiteXYZ.x / whiteSum;
    double wy = whiteXYZ.y / whiteSum;

    bool projected = false;
    double minC = std::min({targetXYZ.x, targetXYZ.y, targetXYZ.z});
    if (minC < 0.0) {
        projected = true;
        double tX = (targetXYZ.x < 0.0) ? (whiteXYZ.x / (whiteXYZ.x - targetXYZ.x)) : 1.0;
        double tY = (targetXYZ.y < 0.0) ? (whiteXYZ.y / (whiteXYZ.y - targetXYZ.y)) : 1.0;
        double tZ = (targetXYZ.z < 0.0) ? (whiteXYZ.z / (whiteXYZ.z - targetXYZ.z)) : 1.0;
        double sWalk = std::min({tX, tY, tZ});
        targetXYZ = {
            std::max(whiteXYZ.x + sWalk * (targetXYZ.x - whiteXYZ.x), 0.0),
            std::max(whiteXYZ.y + sWalk * (targetXYZ.y - whiteXYZ.y), 0.0),
            std::max(whiteXYZ.z + sWalk * (targetXYZ.z - whiteXYZ.z), 0.0)
        };
    }

    double ss = targetXYZ.x + targetXYZ.y + targetXYZ.z;
    if (ss <= 1e-12) return {{0.0, 0.0, 0.0}, 0.0, projected};

    // Continuous C0 radial projection onto 0.995 * CIE 1931 2-deg 5 nm spectral locus convex hull
    double txT = targetXYZ.x / ss;
    double tyT = targetXYZ.y / ss;
    double dxR = txT - wx;
    double dyR = tyT - wy;
    double tMin = 1e9;
    for (const auto& edge : hullEdges) {
        double den = dxR * static_cast<double>(edge.nx_out) + dyR * static_cast<double>(edge.ny_out);
        if (den > 1e-15) {
            double num = (static_cast<double>(edge.ax) - wx) * static_cast<double>(edge.nx_out)
                       + (static_cast<double>(edge.ay) - wy) * static_cast<double>(edge.ny_out);
            tMin = std::min(tMin, num / den);
        }
    }
    if (tMin * kLocusMargin < 1.0) {
        projected = true;
        txT = wx + (tMin * kLocusMargin) * dxR;
        tyT = wy + (tMin * kLocusMargin) * dyR;
    }

    std::array<double, kSpectralBands> si{}, tx{}, ty{}, bw{};
    std::array<bool, kSpectralBands> valid{};
    for (size_t i = 0; i < kSpectralBands; ++i) {
        si[i] = static_cast<double>(xBar[i]) + static_cast<double>(yBar[i]) + static_cast<double>(zBar[i]);
        valid[i] = (si[i] > 1e-9 && scene_prior[i] > 1e-12f);
        if (valid[i]) {
            tx[i] = static_cast<double>(xBar[i]) / si[i];
            ty[i] = static_cast<double>(yBar[i]) / si[i];
            bw[i] = static_cast<double>(scene_prior[i]) * si[i];
        }
    }

    auto evalDual = [&](double c0, double c1, double& phi, double& gx, double& gy,
                        double& h00, double& h01, double& h11, double& W, double& uMax) {
        uMax = -1e300;
        for (size_t i = 0; i < kSpectralBands; ++i)
            if (valid[i]) uMax = std::max(uMax, c0 * tx[i] + c1 * ty[i]);
        W = 0.0;
        double mx = 0.0, my = 0.0;
        std::array<double, kSpectralBands> w{};
        for (size_t i = 0; i < kSpectralBands; ++i) {
            if (!valid[i]) continue;
            double u = c0 * tx[i] + c1 * ty[i];
            w[i] = bw[i] * std::exp(std::max(u - uMax, -200.0));
            W += w[i];
            mx += w[i] * tx[i];
            my += w[i] * ty[i];
        }
        mx /= W;
        my /= W;
        phi = std::log(W) + uMax - (c0 * txT + c1 * tyT);
        gx = mx - txT;
        gy = my - tyT;
        h00 = 0.0; h01 = 0.0; h11 = 0.0;
        for (size_t i = 0; i < kSpectralBands; ++i) {
            if (!valid[i]) continue;
            double pi = w[i] / W;
            double dx = tx[i] - mx;
            double dy = ty[i] - my;
            h00 += pi * dx * dx;
            h01 += pi * dx * dy;
            h11 += pi * dy * dy;
        }
    };

    double c0 = 0.0, c1 = 0.0;
    double phi = 0.0, gx = 0.0, gy = 0.0, h00 = 0.0, h01 = 0.0, h11 = 0.0, W = 0.0, uMax = 0.0;
    for (int iter = 0; iter < 120; ++iter) {
        evalDual(c0, c1, phi, gx, gy, h00, h01, h11, W, uMax);
        if (std::hypot(gx, gy) < 1e-12) break;
        double reg = 1e-14;
        double a00 = h00 + reg, a11 = h11 + reg;
        double det = a00 * a11 - h01 * h01;
        if (det <= 1e-30) break;
        double s0 = -( a11 * gx - h01 * gy) / det;
        double s1 = -(-h01 * gx + a00 * gy) / det;
        double gDotS = gx * s0 + gy * s1;
        double alpha = 1.0;
        for (int ls = 0; ls < 25; ++ls) {
            double p2, g2x, g2y, t00, t01, t11, W2, u2;
            evalDual(c0 + alpha * s0, c1 + alpha * s1, p2, g2x, g2y, t00, t01, t11, W2, u2);
            if (p2 <= phi + 1e-4 * alpha * gDotS) break;
            alpha *= 0.5;
        }
        c0 += alpha * s0;
        c1 += alpha * s1;
    }
    evalDual(c0, c1, phi, gx, gy, h00, h01, h11, W, uMax);

    double refDenom[3] = {0.0, 0.0, 0.0};
    double rawExp[3]   = {0.0, 0.0, 0.0};
    for (size_t i = 0; i < kSpectralBands; ++i) {
        double ref_i = static_cast<double>(ref_illuminant[i]);
        for (int c = 0; c < 3; ++c) refDenom[c] += ref_i * static_cast<double>(film_sens[c][i]);
        if (!valid[i]) continue;
        double u = c0 * tx[i] + c1 * ty[i];
        double S_i = static_cast<double>(scene_prior[i]) * std::exp(std::max(u - uMax, -200.0)) * (ss / W);
        for (int c = 0; c < 3; ++c) rawExp[c] += S_i * static_cast<double>(film_sens[c][i]);
    }
    return {
        { std::max(rawExp[0] / std::max(refDenom[0], 1e-12), 0.0),
          std::max(rawExp[1] / std::max(refDenom[1], 1e-12), 0.0),
          std::max(rawExp[2] / std::max(refDenom[2], 1e-12), 0.0) },
        std::hypot(gx, gy),
        projected
    };
}

// Scene linear Rec.2020-D65 -> AP0-D65 luminance-preserving walk -> exact FP64 film exposure
// When match_working_white_balance == true (default), 18% grey [0.18, 0.18, 0.18] exposes at H = [1, 1, 1].
// When false, film reference exposure uses stock.reference_illuminant_kelvin (simulating tungsten-under-daylight).
inline ExposureOracleResult upsampleSceneToFilmExposure(Vec3d rec2020,
                                                        const ResolvedFilmStock& stock,
                                                        double exposure_ev = 0.0,
                                                        bool match_working_white_balance = true) noexcept
{
    double y = 0.2627002120 * rec2020.x + 0.6779980715 * rec2020.y + 0.0593017165 * rec2020.z;
    if (y <= 0.0) return {{0.0, 0.0, 0.0}, 0.0, false};

    Vec3d d = toVec3d(assets::rec2020ToAP0D65(toArray3d(rec2020)));
    double tr = (d.x < 0.0) ? (y / (y - d.x)) : 1.0;
    double tg = (d.y < 0.0) ? (y / (y - d.y)) : 1.0;
    double tb = (d.z < 0.0) ? (y / (y - d.z)) : 1.0;
    double sWalk = std::min({tr, tg, tb});
    bool outside = (d.x < 0.0 || d.y < 0.0 || d.z < 0.0);
    Vec3d w = {
        std::max(outside ? (y + sWalk * (d.x - y)) : d.x, 0.0),
        std::max(outside ? (y + sWalk * (d.y - y)) : d.y, 0.0),
        std::max(outside ? (y + sWalk * (d.z - y)) : d.z, 0.0)
    };
    double radiance = std::max({w.x, w.y, w.z});
    if (radiance <= 1e-12) return {{0.0, 0.0, 0.0}, 0.0, false};

    Vec3d ap0Unit = {w.x / radiance, w.y / radiance, w.z / radiance};
    Vec3d xyz = toVec3d(assets::rec2020ToXYZ(assets::ap0D65ToRec2020(toArray3d(ap0Unit))));

    const auto& d65 = assets::illuminantD65Norm();
    Spectrum81 stockRef = match_working_white_balance
        ? d65
        : assets::planckianIlluminantNorm(stock.reference_illuminant_kelvin);

    auto res = exactXYZToNormFilmExposure(xyz, stock.spectral_sensitivities, d65, stockRef);
    double gain = std::pow(2.0, exposure_ev);
    double scale = (radiance * gain) / 0.18;
    res.exposure = { res.exposure.x * scale, res.exposure.y * scale, res.exposure.z * scale };
    return res;
}

// Pointwise FilmSimulator oracle from known normalized film exposures H = [H_R, H_G, H_B] (18% grey -> H = [1, 1, 1]):
// Applies neutral-axis-preserving QDI-Hill DIR interlayer coupling + optional spectral donor layers across the
// entire exposure scale so any uniform neutral gray reproduces the imported datasheet curve identically (< 1e-12 D)
// while saturated colors receive full interimage saturation & spectral donor correction.
inline DevelopedSample simulateFilmFromExposurePoint(Vec3d film_exposure,
                                                     const ResolvedFilmStock& stock,
                                                     bool apply_dir = true,
                                                     double bleach_bypass = 0.0,
                                                     const std::array<double, 3>* donor_exposures = nullptr) noexcept
{
    double logH[3] = {
        std::log10(std::max(film_exposure.x, 1e-6)),
        std::log10(std::max(film_exposure.y, 1e-6)),
        std::log10(std::max(film_exposure.z, 1e-6))
    };

    DevelopedSample out{};
    if (!stock.material) return out;
    if (stock.material->layout == DensityLayout::MonoSilver) {
        out.net_d[0] = static_cast<double>(stock.hd_curves[0].evaluate(static_cast<float>(logH[0])));
        return out;
    }

    double dMax[3] = {
        std::max(static_cast<double>(stock.hd_curves[0].dMax()), 1e-6),
        std::max(static_cast<double>(stock.hd_curves[1].dMax()), 1e-6),
        std::max(static_cast<double>(stock.hd_curves[2].dMax()), 1e-6)
    };
    const bool isPositive = (stock.material->polarity == core::FilmPolarity::Positive);
    auto hillRelease = [](double a, double k, double g) noexcept -> double {
        const double ac = std::clamp(a, 0.0, 1.0);
        const double om = 1.0 - ac;
        const double kk = std::max(k, 1e-6);
        const double gg = std::max(g, 0.1);
        if (std::abs(gg - 1.0) < 1e-4) return ac / std::max(ac + kk * om, 1e-8);
        if (std::abs(gg - 2.0) < 1e-4) {
            const double rel = ac * ac, ret = om * om;
            return rel / std::max(rel + kk * ret, 1e-8);
        }
        const double rel = (ac > 0.0) ? std::pow(std::max(ac, 1e-7), gg) : 0.0;
        const double ret = (om > 0.0) ? std::pow(std::max(om, 1e-7), gg) : 0.0;
        return rel / std::max(rel + kk * ret, 1e-8);
    };
    auto releaseOf = [&](int j, double lh) noexcept -> double {
        double d = static_cast<double>(stock.hd_curves[j].evaluate(static_cast<float>(lh)));
        double a = isPositive ? std::clamp(1.0 - d / dMax[j], 0.0, 1.0)
                              : std::clamp(d / dMax[j], 0.0, 1.0);
        return hillRelease(a, static_cast<double>(stock.dir_release_kappa[j]),
                           static_cast<double>(stock.dir_release_gamma[j]));
    };

    double logHEff[3] = {logH[0], logH[1], logH[2]};
    if (apply_dir) {
        const auto& M = stock.dir_matrix_3x3;
        bool hasDir = false;
        for (float v : M) if (std::abs(v) > 1e-9f) { hasDir = true; break; }
        const size_t nDonors = donor_exposures ? std::min<size_t>(stock.donor_layers.size(), 3u) : 0u;
        if (hasDir || nDonors > 0u) {
            double rAct[3] = { releaseOf(0, logH[0]), releaseOf(1, logH[1]), releaseOf(2, logH[2]) };
            double rDonorAct[3] = {0.0, 0.0, 0.0};
            for (size_t m = 0; m < nDonors; ++m) {
                const auto& dl = stock.donor_layers[m];
                const double dLogH = std::log10(std::max((*donor_exposures)[m], 1e-6));
                const double act = std::clamp(static_cast<double>(dl.activation_curve.evaluate(static_cast<float>(dLogH))), 0.0, 1.0);
                rDonorAct[m] = hillRelease(act, static_cast<double>(dl.release_kappa), static_cast<double>(dl.release_gamma));
            }
            for (int r = 0; r < 3; ++r) {
                double inhib = 0.0;
                if (hasDir) {
                    double rNeut[3] = { releaseOf(0, logH[r]), releaseOf(1, logH[r]), releaseOf(2, logH[r]) };
                    inhib += M[r * 3 + 0] * (rAct[0] - rNeut[0])
                           + M[r * 3 + 1] * (rAct[1] - rNeut[1])
                           + M[r * 3 + 2] * (rAct[2] - rNeut[2]);
                }
                for (size_t m = 0; m < nDonors; ++m) {
                    const auto& dl = stock.donor_layers[m];
                    const double actN = std::clamp(static_cast<double>(dl.activation_curve.evaluate(static_cast<float>(logH[r]))), 0.0, 1.0);
                    const double rDonorN = hillRelease(actN, static_cast<double>(dl.release_kappa), static_cast<double>(dl.release_gamma));
                    inhib += static_cast<double>(dl.inhibition[r]) * (rDonorAct[m] - rDonorN);
                }
                logHEff[r] = logH[r] - inhib;
            }
        }
    }

    for (int c = 0; c < 3; ++c) {
        out.net_d[c] = static_cast<double>(stock.hd_curves[c].evaluate(static_cast<float>(logHEff[c])));
    }
    if (bleach_bypass > 0.0 && stock.material->layout == DensityLayout::ColorCMY_Silver) {
        out.net_d[3] = bleach_bypass * (0.2126 * out.net_d[0] + 0.7152 * out.net_d[1] + 0.0722 * out.net_d[2]);
    }
    return out;
}

// Pointwise FilmSimulator oracle: Scene Rec.2020 -> DevelopedFilm analytical net densities [C/Ag, M, Y, Ag]
inline DevelopedSample simulateFilmPoint(Vec3d rec2020,
                                         const ResolvedFilmStock& stock,
                                         double exposure_ev = 0.0,
                                         bool apply_dir = true,
                                         double bleach_bypass = 0.0,
                                         bool match_working_white_balance = true) noexcept
{
    auto expRes = upsampleSceneToFilmExposure(rec2020, stock, exposure_ev, match_working_white_balance);
    std::array<double, 3> donorExp{0.0, 0.0, 0.0};
    const std::array<double, 3>* donorPtr = nullptr;
    if (apply_dir && !stock.donor_layers.empty()) {
        ResolvedFilmStock donorProxy = stock;
        for (size_t m = 0; m < 3u; ++m) {
            const size_t src = (m < stock.donor_layers.size()) ? m : 0u;
            donorProxy.spectral_sensitivities[m] = stock.donor_layers[src].spectral_sensitivity;
        }
        auto dRes = upsampleSceneToFilmExposure(rec2020, donorProxy, exposure_ev, match_working_white_balance);
        donorExp = {dRes.exposure.x, dRes.exposure.y, dRes.exposure.z};
        donorPtr = &donorExp;
    }
    auto out = simulateFilmFromExposurePoint(expRes.exposure, stock, apply_dir, bleach_bypass, donorPtr);
    out.xy_residual = expRes.xy_residual;
    out.projected_to_locus = expRes.projected_to_locus;
    return out;
}

// Exact 81-band FP64 Beer-Lambert film transmittance with Callier specular factor blend
inline std::array<double, kSpectralBands> transmittanceSpectrumFP64(const FilmMaterial& mat,
                                                                    const std::array<double, 4>& net_d,
                                                                    double callier_blend = 0.0) noexcept
{
    std::array<double, kSpectralBands> T{};
    double q[4];
    for (int k = 0; k < 4; ++k) {
        q[k] = 1.0 + std::clamp(callier_blend, 0.0, 1.0) * (static_cast<double>(mat.callier_q[k]) - 1.0);
    }
    for (size_t w = 0; w < kSpectralBands; ++w) {
        double D = static_cast<double>(mat.base_mask_spectrum[w]);
        if (mat.layout == DensityLayout::MonoSilver) {
            D += q[0] * net_d[0] * static_cast<double>(mat.unit_dyes[0][w]);
        } else {
            D += q[0] * net_d[0] * static_cast<double>(mat.unit_dyes[0][w])
               + q[1] * net_d[1] * static_cast<double>(mat.unit_dyes[1][w])
               + q[2] * net_d[2] * static_cast<double>(mat.unit_dyes[2][w]);
            if (mat.layout == DensityLayout::ColorCMY_Silver && net_d[3] != 0.0) {
                D += q[3] * net_d[3] * static_cast<double>(mat.unit_dyes[3][w]);
            }
        }
        T[w] = std::exp(-D * kLn10);
    }
    return T;
}

inline Spectrum81 transmittanceSpectrum(const FilmMaterial& mat,
                                        const std::array<double, 4>& net_d,
                                        double callier_blend = 0.0) noexcept
{
    auto T64 = transmittanceSpectrumFP64(mat, net_d, callier_blend);
    Spectrum81 T{};
    for (size_t w = 0; w < kSpectralBands; ++w) T[w] = static_cast<float>(T64[w]);
    return T;
}

// DirectView lightbox / projection viewing of any DevelopedFilm (slides or inspected negatives)
inline Vec3d directViewFilmXYZ(const FilmMaterial& mat,
                               const std::array<double, 4>& net_d,
                               const Spectrum81& lightbox_illuminant,
                               bool normalize_to_clear_base = false,
                               bool adapt_to_d65 = true,
                               double callier_blend = 0.0) noexcept
{
    const auto& xBar = assets::cieXBar();
    const auto& yBar = assets::cieYBar();
    const auto& zBar = assets::cieZBar();
    auto T = transmittanceSpectrumFP64(mat, net_d, callier_blend);

    double X = 0.0, Y = 0.0, Z = 0.0;
    double wX = 0.0, wY = 0.0, wZ = 0.0;
    for (size_t i = 0; i < kSpectralBands; ++i) {
        double ill = static_cast<double>(lightbox_illuminant[i]);
        double ti = T[i];
        X += ill * ti * static_cast<double>(xBar[i]);
        Y += ill * ti * static_cast<double>(yBar[i]);
        Z += ill * ti * static_cast<double>(zBar[i]);
        double baseT = normalize_to_clear_base
            ? std::exp(-static_cast<double>(mat.base_mask_spectrum[i]) * kLn10)
            : 1.0;
        wX += ill * baseT * static_cast<double>(xBar[i]);
        wY += ill * baseT * static_cast<double>(yBar[i]);
        wZ += ill * baseT * static_cast<double>(zBar[i]);
    }
    double norm = std::max(wY, 1e-12);
    std::array<double, 3> xyz = { X / norm, Y / norm, Z / norm };
    if (adapt_to_d65) {
        std::array<double, 3> srcW = { wX / norm, wY / norm, wZ / norm };
        xyz = assets::bradfordAdaptXYZ(xyz, srcW, assets::whitePointD65XYZ());
    }
    return toVec3d(xyz);
}

// Optical transmission printing: ANY DevelopedFilm -> TransmissionPrintRecipe (release print or interpositive/internegative)
// Viewing-white rule:
//   When adapt_to_lad_white == true (default) and print_stock.has_lad_aim && !print_stock.is_intermediate,
//   chromatic adaptation uses the projected LAD patch white `XYZ(viewing_lamp * T(material, nominal_midgrey_d))`
//   with peak-preserving gain `1 / max(rgb_Rec2020(d=0))` so a darkened-theatre audience sees normally timed greys
//   as neutral rather than blue (matching cinema projection practice and fotufilm-engine).
//   When adapt_to_lad_white == false, adaptation uses the bare viewing lamp white point.
inline TransmissionPrintSample printFilmToTransmissionPrint(const FilmMaterial& source_mat,
                                                            const std::array<double, 4>& source_net_d,
                                                            const ResolvedTransmissionPrint& print_stock,
                                                            const Spectrum81& printer_lamp,
                                                            const Spectrum81& viewing_lamp,
                                                            const std::array<double, 3>& user_timing_logh = {0.0, 0.0, 0.0},
                                                            double callier_blend = 0.0,
                                                            bool adapt_to_lad_white = true) noexcept
{
    auto T = transmittanceSpectrumFP64(source_mat, source_net_d, callier_blend);
    TransmissionPrintSample out{};

    for (int c = 0; c < 3; ++c) {
        double e = 0.0;
        for (size_t w = 0; w < kSpectralBands; ++w) {
            e += static_cast<double>(printer_lamp[w]) * T[w]
               * static_cast<double>(print_stock.spectral_sensitivities[c][w]);
        }
        double lh = std::log10(std::max(e, 1e-12))
                  + static_cast<double>(print_stock.timing_offset_logh[c])
                  + user_timing_logh[c];
        out.print_log_h[c] = lh;
        out.print_net_d[c] = static_cast<double>(print_stock.hd_curves[c].evaluate(static_cast<float>(lh)));
    }
    if (print_stock.material) {
        std::optional<assets::BaseAwareDyeUnmixer> saUnmix;
        if (print_stock.curves_are_status_a) {
            std::array<Spectrum81, 3> pDyes = {
                print_stock.material->unit_dyes[0],
                print_stock.material->unit_dyes[1],
                print_stock.material->unit_dyes[2]
            };
            Spectrum81 zeroBase{};
            saUnmix.emplace(assets::BaseAwareDyeUnmixer::forBasis(pDyes, zeroBase, assets::IntegralBasis::StatusA));
        }
        auto toAnalytical = [&](const std::array<double, 4>& dIn) -> std::array<double, 4> {
            if (!saUnmix) return dIn;
            auto a = saUnmix->unmixNetDensity({dIn[0], dIn[1], dIn[2]}, false).analytical_net_d;
            return {a[0], a[1], a[2], dIn[3]};
        };
        if (adapt_to_lad_white && print_stock.has_lad_aim && !print_stock.is_intermediate) {
            const auto& xBar = assets::cieXBar();
            const auto& yBar = assets::cieYBar();
            const auto& zBar = assets::cieZBar();
            auto evalRawXYZ = [&](const std::array<double, 4>& d) {
                auto Tp = transmittanceSpectrumFP64(*print_stock.material, toAnalytical(d), 0.0);
                double X = 0.0, Y = 0.0, Z = 0.0;
                for (size_t i = 0; i < kSpectralBands; ++i) {
                    double s = static_cast<double>(viewing_lamp[i]) * Tp[i];
                    X += s * static_cast<double>(xBar[i]);
                    Y += s * static_cast<double>(yBar[i]);
                    Z += s * static_cast<double>(zBar[i]);
                }
                return std::array<double, 3>{X, Y, Z};
            };
            std::array<double, 4> ladD = {
                static_cast<double>(print_stock.material->nominal_midgrey_d[0]),
                static_cast<double>(print_stock.material->nominal_midgrey_d[1]),
                static_cast<double>(print_stock.material->nominal_midgrey_d[2]),
                0.0
            };
            auto rawClear = evalRawXYZ({0.0, 0.0, 0.0, 0.0});
            auto rawLad   = evalRawXYZ(ladD);
            auto rawPix   = evalRawXYZ(out.print_net_d);
            double normClearY = std::max(rawClear[1], 1e-12);
            double normLadY   = std::max(rawLad[1], 1e-12);
            std::array<double, 3> ladWhite = {rawLad[0] / normLadY, 1.0, rawLad[2] / normLadY};
            auto d65W = assets::whitePointD65XYZ();
            auto clearAdapt = assets::bradfordAdaptXYZ(
                {rawClear[0] / normClearY, rawClear[1] / normClearY, rawClear[2] / normClearY},
                ladWhite, d65W);
            auto clearP3 = assets::xyzToDisplayP3(clearAdapt);
            double gain = 1.0 / std::max({clearP3[0], clearP3[1], clearP3[2], 1e-6});
            auto pixAdapt = assets::bradfordAdaptXYZ(
                {rawPix[0] / normClearY, rawPix[1] / normClearY, rawPix[2] / normClearY},
                ladWhite, d65W);
            std::array<double, 3> xyzScaled = {pixAdapt[0] * gain, pixAdapt[1] * gain, pixAdapt[2] * gain};
            out.xyz_d65 = toVec3d(xyzScaled);
            out.rec2020 = toVec3d(assets::xyzToRec2020(xyzScaled));
        } else {
            out.xyz_d65 = directViewFilmXYZ(*print_stock.material, toAnalytical(out.print_net_d), viewing_lamp, false, true, 0.0);
            out.rec2020 = toVec3d(assets::xyzToRec2020(toArray3d(out.xyz_d65)));
        }
    }
    return out;
}

// Multi-pass reflection printing (supports single-pass RA-4 color AND multi-pass split-grade B&W VC paper!)
// Linear latent exposure accumulates additively per emulsion component across enlarger passes BEFORE H&D evaluation.
inline ReflectionPrintSample printFilmToReflectionPaperSplitGrade(const FilmMaterial& source_mat,
                                                                  const std::array<double, 4>& source_net_d,
                                                                  const ResolvedReflectionPaper& paper,
                                                                  std::span<const EnlargerExposurePass> passes,
                                                                  const Spectrum81& viewing_illuminant) noexcept
{
    ReflectionPrintSample out{};
    const auto& xBar = assets::cieXBar();
    const auto& yBar = assets::cieYBar();
    const auto& zBar = assets::cieZBar();

    if (paper.is_monochrome) {
        // Each VC emulsion component integrates total linear exposure across all enlarger passes
        double totalSilverD = 0.0;
        for (const auto& comp : paper.components) {
            if (comp.spectral_sensitivities.empty() || comp.curves.empty()) continue;
            const auto& sens = comp.spectral_sensitivities[0];
            double H_total = 0.0;
            for (const auto& pass : passes) {
                auto T = transmittanceSpectrumFP64(source_mat, source_net_d, pass.callier_blend);
                double timeScale = std::pow(2.0, pass.exposure_stops) * std::pow(10.0, pass.timing_offset_logh[0]);
                double hPass = 0.0;
                for (size_t w = 0; w < kSpectralBands; ++w) {
                    hPass += static_cast<double>(pass.lamp_spectrum[w])
                           * static_cast<double>(pass.filter_transmittance[w])
                           * T[w]
                           * static_cast<double>(sens[w]);
                }
                H_total += timeScale * hPass;
            }
            double logH = std::log10(std::max(H_total, 1e-12));
            totalSilverD += static_cast<double>(comp.curves[0].evaluate(static_cast<float>(logH)));
        }
        out.paper_net_d = {totalSilverD, 0.0, 0.0};
        for (size_t w = 0; w < kSpectralBands; ++w) {
            double R = static_cast<double>(paper.substrate_reflectance[w])
                     * std::exp(-totalSilverD * static_cast<double>(paper.unit_dyes[0][w]) * kLn10);
            out.reflectance[w] = static_cast<float>(R);
        }
    } else {
        // Color RA-4 paper (summing linear exposures per R/G/B record across passes)
        std::array<double, 3> totalDyeD{0.0, 0.0, 0.0};
        for (const auto& comp : paper.components) {
            if (comp.spectral_sensitivities.size() < 3 || comp.curves.size() < 3) continue;
            std::array<double, 3> H_total{0.0, 0.0, 0.0};
            for (const auto& pass : passes) {
                auto T = transmittanceSpectrumFP64(source_mat, source_net_d, pass.callier_blend);
                double baseScale = std::pow(2.0, pass.exposure_stops);
                for (int c = 0; c < 3; ++c) {
                    double hPass = 0.0;
                    for (size_t w = 0; w < kSpectralBands; ++w) {
                        hPass += static_cast<double>(pass.lamp_spectrum[w])
                               * static_cast<double>(pass.filter_transmittance[w])
                               * T[w]
                               * static_cast<double>(comp.spectral_sensitivities[c][w]);
                    }
                    H_total[c] += baseScale * std::pow(10.0, pass.timing_offset_logh[c]) * hPass;
                }
            }
            for (int c = 0; c < 3; ++c) {
                double logH = std::log10(std::max(H_total[c], 1e-12));
                totalDyeD[c] += static_cast<double>(comp.curves[c].evaluate(static_cast<float>(logH)));
            }
        }
        out.paper_net_d = totalDyeD;
        for (size_t w = 0; w < kSpectralBands; ++w) {
            double D = totalDyeD[0] * static_cast<double>(paper.unit_dyes[0][w])
                     + totalDyeD[1] * static_cast<double>(paper.unit_dyes[1][w])
                     + totalDyeD[2] * static_cast<double>(paper.unit_dyes[2][w]);
            out.reflectance[w] = static_cast<float>(
                static_cast<double>(paper.substrate_reflectance[w]) * std::exp(-D * kLn10));
        }
    }

    double X = 0.0, Y = 0.0, Z = 0.0;
    Vec3d srcW = illuminantXYZ(viewing_illuminant);
    double invWY = 1.0 / std::max(srcW.y, 1e-12);
    for (size_t i = 0; i < kSpectralBands; ++i) {
        double illR = static_cast<double>(viewing_illuminant[i]) * static_cast<double>(out.reflectance[i]);
        X += illR * static_cast<double>(xBar[i]);
        Y += illR * static_cast<double>(yBar[i]);
        Z += illR * static_cast<double>(zBar[i]);
    }
    std::array<double, 3> xyz = { X * invWY, Y * invWY, Z * invWY };
    std::array<double, 3> srcWNorm = { srcW.x * invWY, 1.0, srcW.z * invWY };
    auto xyzD65 = assets::bradfordAdaptXYZ(xyz, srcWNorm, assets::whitePointD65XYZ());
    out.xyz_d65 = toVec3d(xyzD65);
    out.rec2020 = toVec3d(assets::xyzToRec2020(xyzD65));
    return out;
}

// Exact 3x3 Jacobian J[c][k] = d(log10 H_print[c]) / d(d_film[k]) for preview variance mapping
inline std::array<std::array<double, 3>, 3> computeFilmToPrintJacobian(
    const FilmMaterial& source_mat,
    const std::array<double, 4>& source_net_d,
    const std::array<Spectrum81, 3>& receiver_sens,
    const Spectrum81& printer_lamp,
    double callier_blend = 0.0) noexcept
{
    auto T = transmittanceSpectrumFP64(source_mat, source_net_d, callier_blend);
    std::array<std::array<double, 3>, 3> J{};
    for (int c = 0; c < 3; ++c) {
        double denom = 0.0;
        double num[3] = {0.0, 0.0, 0.0};
        for (size_t w = 0; w < kSpectralBands; ++w) {
            double wt = static_cast<double>(printer_lamp[w]) * T[w]
                      * static_cast<double>(receiver_sens[c][w]);
            denom += wt;
            for (int k = 0; k < 3; ++k) {
                double q = 1.0 + std::clamp(callier_blend, 0.0, 1.0)
                               * (static_cast<double>(source_mat.callier_q[k]) - 1.0);
                num[k] += wt * q * static_cast<double>(source_mat.unit_dyes[k][w]);
            }
        }
        double invD = 1.0 / std::max(denom, 1e-30);
        for (int k = 0; k < 3; ++k) J[c][k] = -num[k] * invD;
    }
    return J;
}

// CIE Lab (D65 reference white) and exact Sharma-Wu-Dalal CIEDE2000
inline CIELab xyzToLabD65(Vec3d xyz) noexcept {
    const auto wp = assets::whitePointD65XYZ();
    auto f = [](double t) {
        constexpr double eps = 216.0 / 24389.0;
        constexpr double kap = 24389.0 / 27.0;
        return (t > eps) ? std::cbrt(t) : (kap * t + 16.0) / 116.0;
    };
    double fx = f(std::max(xyz.x, 0.0) / wp[0]);
    double fy = f(std::max(xyz.y, 0.0) / wp[1]);
    double fz = f(std::max(xyz.z, 0.0) / wp[2]);
    return { 116.0 * fy - 16.0, 500.0 * (fx - fy), 200.0 * (fy - fz) };
}

inline double ciede2000(CIELab lab1, CIELab lab2) noexcept {
    constexpr double kPi = 3.14159265358979323846;
    auto deg2rad = [&](double d) { return d * (kPi / 180.0); };
    auto rad2deg = [&](double r) { return r * (180.0 / kPi); };

    double C1 = std::hypot(lab1.a, lab1.b);
    double C2 = std::hypot(lab2.a, lab2.b);
    double Cbar = 0.5 * (C1 + C2);
    double Cbar7 = std::pow(Cbar, 7.0);
    double G = 0.5 * (1.0 - std::sqrt(Cbar7 / (Cbar7 + std::pow(25.0, 7.0))));
    double a1p = (1.0 + G) * lab1.a;
    double a2p = (1.0 + G) * lab2.a;
    double C1p = std::hypot(a1p, lab1.b);
    double C2p = std::hypot(a2p, lab2.b);

    auto hpFunc = [&](double b, double ap) {
        if (b == 0.0 && ap == 0.0) return 0.0;
        double h = rad2deg(std::atan2(b, ap));
        return (h < 0.0) ? (h + 360.0) : h;
    };
    double h1p = hpFunc(lab1.b, a1p);
    double h2p = hpFunc(lab2.b, a2p);

    double dLp = lab2.L - lab1.L;
    double dCp = C2p - C1p;
    double dhp = 0.0;
    if (C1p * C2p != 0.0) {
        double dh = h2p - h1p;
        if (std::abs(dh) <= 180.0) dhp = dh;
        else if (dh > 180.0) dhp = dh - 360.0;
        else dhp = dh + 360.0;
    }
    double dHp = 2.0 * std::sqrt(C1p * C2p) * std::sin(deg2rad(0.5 * dhp));

    double Lpbar = 0.5 * (lab1.L + lab2.L);
    double Cpbar = 0.5 * (C1p + C2p);
    double hpbar = h1p + h2p;
    if (C1p * C2p != 0.0) {
        if (std::abs(h1p - h2p) <= 180.0) hpbar = 0.5 * (h1p + h2p);
        else if (h1p + h2p < 360.0) hpbar = 0.5 * (h1p + h2p + 360.0);
        else hpbar = 0.5 * (h1p + h2p - 360.0);
    }

    double T = 1.0 - 0.17 * std::cos(deg2rad(hpbar - 30.0))
                   + 0.24 * std::cos(deg2rad(2.0 * hpbar))
                   + 0.32 * std::cos(deg2rad(3.0 * hpbar + 6.0))
                   - 0.20 * std::cos(deg2rad(4.0 * hpbar - 63.0));
    double dTheta = 30.0 * std::exp(-std::pow((hpbar - 275.0) / 25.0, 2.0));
    double Cpbar7 = std::pow(Cpbar, 7.0);
    double Rc = 2.0 * std::sqrt(Cpbar7 / (Cpbar7 + std::pow(25.0, 7.0)));
    double Lpbar50 = Lpbar - 50.0;
    double Sl = 1.0 + (0.015 * Lpbar50 * Lpbar50) / std::sqrt(20.0 + Lpbar50 * Lpbar50);
    double Sc = 1.0 + 0.045 * Cpbar;
    double Sh = 1.0 + 0.015 * Cpbar * T;
    double Rt = -std::sin(deg2rad(2.0 * dTheta)) * Rc;

    double termL = dLp / Sl;
    double termC = dCp / Sc;
    double termH = dHp / Sh;
    return std::sqrt(termL * termL + termC * termC + termH * termH + Rt * termC * termH);
}

} // namespace film::oracle
