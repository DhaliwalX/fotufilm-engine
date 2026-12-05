#pragma once
// Authoritative 81-band (380-780 nm, 5 nm) colorimetric and densitometric reference tables
// for FilmAssets and FilmTestOracle.

#include "film/core/types.hpp"
#include <array>
#include <span>
#include <utility>
#include <vector>

namespace film::assets {

using core::kSpectralBands;
using core::kSpectralMinNm;
using core::kSpectralStepNm;
using core::Spectrum81;

struct LocusHullEdge {
    float ax;
    float ay;
    float nx_out;
    float ny_out;
};

// Published CIE 1931 2-deg color matching functions (380..780 nm, 5 nm)
const Spectrum81& cieXBar() noexcept;
const Spectrum81& cieYBar() noexcept;
const Spectrum81& cieZBar() noexcept;

// Published CIE D65 standard illuminant normalized so sum(D65 * yBar) == 1.0
const Spectrum81& illuminantD65Norm() noexcept;

// Calibrated 5400 K filtered cinema xenon projection illuminant normalized so sum(S * yBar) == 1.0
const Spectrum81& illuminantXenonProjectionNorm() noexcept;

// Three-beam additive cinema release printer spectral beams (3200K tungsten through R/G/B dichroic filters)
const std::array<Spectrum81, 3>& releasePrinterBeams() noexcept;

// Solve non-negative additive cinema release printer lamp hitting target receiver exposures through mid-grey film
Spectrum81 solveAdditiveReleasePrinterLamp(const Spectrum81& midgrey_transmittance,
                                           const std::array<Spectrum81, 3>& print_sens,
                                           const std::array<double, 3>& target_relative_e) noexcept;

// D65 white point tristimulus XYZ (Y == 1.0)
std::array<double, 3> whitePointD65XYZ() noexcept;

// Planckian blackbody spectrum at kelvin K, normalized so sum(S * yBar) == 1.0
Spectrum81 planckianIlluminantNorm(float kelvin) noexcept;

// CIE 15 daylight spectrum at kelvin K (4000..25000 K), normalized so sum(S * yBar) == 1.0
Spectrum81 illuminantDaylightNorm(float kelvin) noexcept;

// Hybrid locus spectrum matching Illuminant.atLocus: Planckian <= 4000 K, CIE daylight >= 5000 K,
// smoothstep blend in (4000, 5000) K, normalized so sum(S * yBar) == 1.0
Spectrum81 illuminantAtLocusNorm(float kelvin) noexcept;

// Canonical public synthetic negative dye basis & mid-mask reference illuminant used by DigitalReferenceUnmixer
const std::array<Spectrum81, 3>& digitalReferenceKodakNegativeDyes() noexcept;
const Spectrum81& digitalReferenceIlluminant() noexcept;

// Smooth Gaussian spectral curve on the 81-band grid
Spectrum81 gaussianSpectrum(float center_nm, float fwhm_nm, float peak = 1.0f) noexcept;

// Resample an arbitrary uniformly-spaced spectrum onto the canonical 81-band (380..780 nm, 5 nm) grid
Spectrum81 resampleSpectrum81(float start_nm, float step_nm, std::span<const float> values) noexcept;

// Normalize a (potentially signed) dye spectrum so max_lambda(eps) == 1.0 D; returns {unit_spectrum, peak}.
std::pair<Spectrum81, float> normalizeUnitPeak(const Spectrum81& raw) noexcept;

// Exact 41-edge CCW convex hull of CIE 1931 2-deg 5 nm spectral locus chromaticities
std::span<const LocusHullEdge> spectralLocusHullEdges() noexcept;

// ISO 5-3 Status A spectral products (Hunt, The Reproduction of Colour, 6th ed., Table 14.1; peaks 620/530/440 nm),
// normalized so sum_i W_c[i] == 1.0 per channel (Red=0, Green=1, Blue=2).
const std::array<Spectrum81, 3>& isoStatusAWeights() noexcept;

// ISO 5-3 Status M spectral products (Hunt, The Reproduction of Colour, 6th ed., Table 14.1, columns P_MR/P_MG/P_MB;
// peaks 640/540/450 nm), normalized so sum_i W_c[i] == 1.0 per channel (Red=0, Green=1, Blue=2).
const std::array<Spectrum81, 3>& isoStatusMWeights() noexcept;

// ISO 5-3 Visual Diffuse transmission densitometry weighting (S_H * yBar, Hunt Table 14.1 influx spectrum S_H),
// normalized so sum_i W[i] == 1.0.
const Spectrum81& visualDiffuseWeights() noexcept;

// SMPTE RP 180-1999 Table 1 telecine / Cineon printing-density receiver sensitivities
// (peaks at 670/530/430 nm), normalized so sum_i W_c[i] == 1.0 per channel (Red=0, Green=1, Blue=2).
const std::array<Spectrum81, 3>& smpteRp180TelecineWeights() noexcept;

// Standard 3x3 color matrices (Rec.2020 <-> XYZ <-> AP0-D65, plus Bradford chromatic adaptation)
std::array<double, 3> rec2020ToXYZ(const std::array<double, 3>& rgb) noexcept;
std::array<double, 3> xyzToRec2020(const std::array<double, 3>& xyz) noexcept;
std::array<double, 3> rec2020ToAP0D65(const std::array<double, 3>& rgb) noexcept;
std::array<double, 3> ap0D65ToRec2020(const std::array<double, 3>& ap0) noexcept;
std::array<double, 3> bradfordAdaptXYZ(const std::array<double, 3>& xyz,
                                       const std::array<double, 3>& srcWhiteXYZ,
                                       const std::array<double, 3>& dstWhiteXYZ) noexcept;

} // namespace film::assets
