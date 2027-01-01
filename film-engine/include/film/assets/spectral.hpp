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

// The three beams together at `beam_gain`, for a print film with no published aim to balance them to
Spectrum81 fixedReleasePrinterLamp(const std::array<double, 3>& beam_gain) noexcept;

// Solve non-negative additive cinema release printer lamp hitting target receiver exposures through mid-grey film
Spectrum81 solveAdditiveReleasePrinterLamp(const Spectrum81& midgrey_transmittance,
                                           const std::array<Spectrum81, 3>& print_sens,
                                           const std::array<double, 3>& target_relative_e,
                                           const std::array<double, 3>& beam_gain = {1.0, 1.0, 1.0},
                                           double* out_untimed_peak = nullptr) noexcept;

// Optical enlarger filtered tungsten spectrum matching PrinterProfile.filteredSpectrum:
// Planckian lamp (normalized at 560 nm) attenuated by synthetic Gaussian magenta (550 nm) and logistic yellow (500 nm).
Spectrum81 evaluatePrinterProfileSpectrum(float kelvin, float magenta, float yellow) noexcept;

// D65 white point tristimulus XYZ (Y == 1.0)
std::array<double, 3> whitePointD65XYZ() noexcept;

// Planckian blackbody spectrum at kelvin K, normalized so sum(S * yBar) == 1.0
Spectrum81 planckianIlluminantNorm(float kelvin) noexcept;

// CIE 15 daylight spectrum at kelvin K (4000..25000 K), normalized so sum(S * yBar) == 1.0
Spectrum81 illuminantDaylightNorm(float kelvin) noexcept;

// Hybrid locus spectrum matching Illuminant.atLocus: Planckian <= 4000 K, CIE daylight >= 5000 K,
// smoothstep blend in (4000, 5000) K, normalized so sum(S * yBar) == 1.0
Spectrum81 illuminantAtLocusNorm(float kelvin) noexcept;

// Viewing lamp SPD for a requested color temperature in Kelvin:
//   - kelvin <= 0: ISO 3664 D50 (5003 K)
//   - ~6500/6504 K: published CIE D65
//   - >= 4000 K: CIE 15 daylight locus
//   - < 4000 K: Planckian blackbody (e.g. 3200 K halogen slide projector)
Spectrum81 viewingLampForKelvin(float kelvin) noexcept;

// Direct-view backlight SPD: physical transparency slides (Positive) default to ISO 3664 D50 (5003 K);
// unprinted negatives default to neutral D65 inspection light; explicit kelvin > 0 uses viewingLampForKelvin.
Spectrum81 directViewLampForKelvin(float kelvin, core::FilmPolarity polarity) noexcept;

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

// Minilab LED scanner sensitivities (630/545/465 nm Gaussians, sigma 8.5/14/9.5 nm), normalized under D65.
const std::array<Spectrum81, 3>& labScanSensitivities() noexcept;

// SMPTE RP 180-1999 telecine sensitivities normalized under D65 (matches SpectralGrid.telecineSensitivity).
const std::array<Spectrum81, 3>& telecineSensitivities() noexcept;

// Shift measured RA-4 paper sensitivity curves to custom Digital Reference ReceiverBands peaks (nm),
// normalized under D65 (matches DigitalReferenceReceiver ReceiverBands.sensitivity).
std::array<Spectrum81, 3> shiftReceiverBands(const std::array<Spectrum81, 3>& paper_sens,
                                             const std::array<float, 3>& peaks_nm) noexcept;

// Analytical softplus H&D curves for Lab Scan and Telecine (net density above D-min)
inline constexpr float kLabScanRange                 = 3.6f;
inline constexpr float kTelecineRange                = 2.772f; // 4.4 * (-0.92 - (-1.55)) — BS 4563 / Rec.709 broadcast range
inline constexpr float kLabScanCastCeiling           = 0.029f;
inline constexpr std::array<float, 2> kLabScanReferenceMidRatio = {0.5609019f, -0.444564f};
inline constexpr std::array<float, 3> kLabScanReferenceBalance  = {1.0579212f, 1.0f, 0.880968f};

float evalSoftplusCurveNetDensity(float log_h, float gamma, float toe, float toe_w,
                                  float shoulder, float shoulder_w) noexcept;
float invertSoftplusCurveNetDensity(float target_net_d, float gamma, float toe, float toe_w,
                                    float shoulder, float shoulder_w) noexcept;
float evalLabScanCurveNetDensity(float log_h) noexcept;
float labScanCurveMidpoint() noexcept;
float evalTelecineCurveNetDensity(float log_h) noexcept;
float telecineCurveMidpoint() noexcept;

// Lab Scan reference-anchored cast offset (clamped to kLabScanCastCeiling) and Oklab minilab finish
std::array<float, 3> computeLabScanReferenceCastOffset(const std::array<double, 3>& mid_energy,
                                                       bool is_monochrome) noexcept;
std::array<float, 3> heldToGamut(const std::array<float, 3>& rgb, float luminance) noexcept;
std::array<float, 3> compressedToDisplayGamut(const std::array<float, 3>& rgb,
                                              float luminance,
                                              float knee = 0.9f) noexcept;
std::array<float, 3> applyLabScanFinish(const std::array<float, 3>& p3,
                                        float strength = 1.0f,
                                        bool chromatic = true,
                                        float floor_luma = 0.0f) noexcept;

// Standard 3x3 color matrices (Rec.2020 <-> XYZ <-> Display P3 <-> sRGB <-> AP0-D65, plus Bradford)
std::array<double, 3> rec2020ToXYZ(const std::array<double, 3>& rgb) noexcept;
std::array<double, 3> xyzToRec2020(const std::array<double, 3>& xyz) noexcept;
std::array<double, 3> xyzToDisplayP3(const std::array<double, 3>& xyz) noexcept;
std::array<double, 3> displayP3ToXYZ(const std::array<double, 3>& rgb) noexcept;
std::array<float, 3>  linearDisplayP3ToSRGB(const std::array<float, 3>& p3) noexcept;
std::array<float, 3>  linearSRGBToDisplayP3(const std::array<float, 3>& srgb) noexcept;
std::array<float, 3>  linearRec2020ToDisplayP3(const std::array<float, 3>& r2020) noexcept;
std::array<float, 3>  linearDisplayP3ToRec2020(const std::array<float, 3>& p3) noexcept;
std::array<double, 3> rec2020ToAP0D65(const std::array<double, 3>& rgb) noexcept;
std::array<double, 3> ap0D65ToRec2020(const std::array<double, 3>& ap0) noexcept;
std::array<double, 3> bradfordAdaptXYZ(const std::array<double, 3>& xyz,
                                       const std::array<double, 3>& srcWhiteXYZ,
                                       const std::array<double, 3>& dstWhiteXYZ) noexcept;

} // namespace film::assets
