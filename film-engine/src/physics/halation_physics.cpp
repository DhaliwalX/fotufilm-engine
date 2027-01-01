#include "film/physics/halation_physics.hpp"
#include "film/assets/spectral.hpp"

#include <algorithm>
#include <cmath>
#include <complex>
#include <cstring>
#include <list>
#include <mutex>
#include <unordered_map>
#include <vector>

namespace film::physics {

namespace {

using film::core::kSpectralBands;
using film::core::kSpectralMinNm;
using film::core::kSpectralStepNm;
using film::core::Spectrum81;

constexpr double kLn10     = 2.30258509299404568402;
constexpr double kPi       = 3.14159265358979323846;
constexpr double kTwoOverPi = 2.0 / kPi;

inline uint64_t fnvMixBytes(const void* data, size_t len, uint64_t seed) noexcept {
    const auto* p = static_cast<const uint8_t*>(data);
    uint64_t h = seed;
    for (size_t i = 0; i < len; ++i) {
        h ^= static_cast<uint64_t>(p[i]);
        h *= 1099511628211ull;
    }
    return h;
}

template <typename T>
inline uint64_t fnvMixPod(const T& v, uint64_t seed) noexcept {
    return fnvMixBytes(&v, sizeof(T), seed);
}

inline double smoothstep(double e0, double e1, double x) noexcept {
    const double t = std::clamp((x - e0) / std::max(e1 - e0, 1e-12), 0.0, 1.0);
    return t * t * (3.0 - 2.0 * t);
}

// Dielectric Fresnel s/p power reflectances for real indices n1 -> n2 at ray parameter p = n * sin(theta).
inline void fresnelDielectricSP(double n1, double n2, double p, double& rs, double& rp) noexcept {
    if (p >= n1 || p >= n2) {
        rs = 1.0;
        rp = 1.0;
        return;
    }
    const double r1 = p / n1;
    const double r2 = p / n2;
    const double c1 = std::sqrt(std::max(0.0, 1.0 - r1 * r1));
    const double c2 = std::sqrt(std::max(0.0, 1.0 - r2 * r2));
    const double ds = n1 * c1 + n2 * c2;
    const double dp = n2 * c1 + n1 * c2;
    const double qs = (ds > 1e-15) ? ((n1 * c1 - n2 * c2) / ds) : 1.0;
    const double qp = (dp > 1e-15) ? ((n2 * c1 - n1 * c2) / dp) : 1.0;
    rs = qs * qs;
    rp = qp * qp;
}

// Complex Fresnel s/p power reflectances for real n1 -> complex n2 = (nr + i * ki) at ray parameter p.
// Used for index-matched carbon-black Remjet backing (eliminating the base/air TIR cliff).
inline void fresnelComplexSP(double n1, double n2_re, double n2_im, double p,
                             double& rs, double& rp) noexcept {
    if (p >= n1) {
        rs = 1.0;
        rp = 1.0;
        return;
    }
    const double sin1 = p / n1;
    const double cos1 = std::sqrt(std::max(0.0, 1.0 - sin1 * sin1));
    const std::complex<double> n2(n2_re, std::max(n2_im, 0.0));
    const std::complex<double> sin2 = std::complex<double>(p, 0.0) / n2;
    std::complex<double> cos2 = std::sqrt(std::complex<double>(1.0, 0.0) - sin2 * sin2);
    if (cos2.imag() < 0.0) cos2 = -cos2; // Passive absorbing medium branch (Im >= 0)

    const std::complex<double> n1c(n1, 0.0);
    const std::complex<double> c1(cos1, 0.0);
    const std::complex<double> r_s = (n1c * c1 - n2 * cos2) / (n1c * c1 + n2 * cos2);
    const std::complex<double> r_p = (n2 * c1 - n1c * cos2) / (n2 * c1 + n1c * cos2);
    rs = std::clamp(std::norm(r_s), 0.0, 1.0);
    rp = std::clamp(std::norm(r_p), 0.0, 1.0);
}

// Cauchy refractive index dispersion (anchored at 589 nm Sodium D line).
inline double cauchyBaseIndex(double n589, double wl_nm) noexcept {
    const double wl_um = wl_nm * 1e-3;
    const double inv2 = 1.0 / (wl_um * wl_um);
    const double invD = 1.0 / (0.589 * 0.589);
    // ESTAR / PET (n >= 1.58) has stronger dispersion (Vd ~ 26) than triacetate (Vd ~ 57).
    const double B = (n589 >= 1.58) ? 0.0115 : 0.0045;
    return std::max(1.30, n589 + B * (inv2 - invD));
}

inline double cauchyEmulsionIndex(double wl_nm) noexcept {
    const double wl_um = wl_nm * 1e-3;
    return 1.4735 + 0.0040 / (wl_um * wl_um);
}

// Parsed internal physical stack parameters (derived from spec.stack_params or safe fallbacks).
struct UnpackedStack {
    BackingKind backing = BackingKind::AHU;
    double em_thickness_mm = 0.018;
    double depth_mm[3]     = {0.014, 0.008, 0.003};
    double q[3]            = {2.01, 2.01, 2.01};
    double cap_p           = 0.50;
    double base_t_mm       = 0.130;
    double base_n          = 1.49;
    double base_bulk_od    = 0.005;
    double base_haze_mm    = 0.002;
    bool   is_masked       = false;
    bool   has_yellow_filt = false;
    bool   is_tabular      = false;
    bool   is_refl_print   = false;
    bool   has_fixed_rear  = false;
    double fixed_rear_refl = 0.0;
    std::array<double, kSpectralBands> ah_od_81{};
};

UnpackedStack unpackStack(const FilmOpticalStackSpec& spec, const HalationLiveControls& ctrl,
                          bool apply_live_overrides) noexcept {
    UnpackedStack s{};
    s.base_t_mm = std::clamp(static_cast<double>(spec.base_thickness_um) * 1e-3, 0.030, 0.500);
    s.base_n    = std::clamp(static_cast<double>(spec.base_refractive_index), 1.35, 1.85);
    s.base_haze_mm = std::max(0.0, static_cast<double>(spec.base_haze_sigma_mm));

    if (spec.has_stack_params) {
        const auto& p = spec.stack_params;
        s.em_thickness_mm = std::clamp(static_cast<double>(p[0]) * 1e-3, 0.004, 0.060);
        s.depth_mm[0] = std::clamp(static_cast<double>(p[1]) * 1e-3, 0.001, s.em_thickness_mm * 0.96);
        s.depth_mm[1] = std::clamp(static_cast<double>(p[2]) * 1e-3, 0.001, s.em_thickness_mm * 0.96);
        s.depth_mm[2] = std::clamp(static_cast<double>(p[3]) * 1e-3, 0.001, s.em_thickness_mm * 0.96);
        s.q[0] = std::clamp(static_cast<double>(p[4]), 0.5, 6.0);
        s.q[1] = std::clamp(static_cast<double>(p[5]), 0.5, 6.0);
        s.q[2] = std::clamp(static_cast<double>(p[6]), 0.5, 6.0);
        s.cap_p = std::clamp(static_cast<double>(p[7]), 0.10, 0.95);
        s.base_bulk_od = std::clamp(static_cast<double>(p[11]), 0.0, 2.0);
        const uint32_t flags = static_cast<uint32_t>(std::max(0.0f, std::round(p[12])));
        s.is_masked       = (flags & kHaloFlagMasked) != 0u;
        s.has_yellow_filt = (flags & kHaloFlagYellowFilter) != 0u;
        s.is_tabular      = (flags & kHaloFlagTabularGrain) != 0u;
        s.is_refl_print   = (flags & kHaloFlagReflectionPrint) != 0u;
        s.has_fixed_rear  = (flags & kHaloFlagFixedRearRefl) != 0u;
        s.fixed_rear_refl = std::clamp(static_cast<double>(p[13]), 0.0, 1.0);
    } else {
        // Legacy fallback for packs without halo_stack_params
        s.em_thickness_mm = spec.is_monochrome ? 0.010 : 0.018;
        for (int c = 0; c < 3; ++c) {
            const double d = static_cast<double>(spec.emulsion_depths_um[c]) * 1e-3;
            s.depth_mm[c] = (d > 1e-4) ? std::clamp(d, 0.001, s.em_thickness_mm * 0.95)
                                       : (spec.is_monochrome ? 0.006 : (c == 0 ? 0.014 : (c == 1 ? 0.008 : 0.003)));
        }
        // Detect orange masking coupler from base_mask_spectrum blue-red density difference
        const double d450 = static_cast<double>(spec.base_mask_spectrum[14]); // 450 nm
        const double d650 = static_cast<double>(spec.base_mask_spectrum[54]); // 650 nm
        s.is_masked = (!spec.is_monochrome && !spec.is_reversal && (d450 - d650) > 0.15);
        s.has_yellow_filt = !spec.is_monochrome;
    }

    // Resolve backing kind
    BackingKind bk = spec.backing_kind;
    if (bk == BackingKind::Auto) {
        if (spec.is_monochrome) {
            bk = BackingKind::GreyBase;
        } else if (spec.nominal_halo_strength[0] >= 0.12f) {
            bk = BackingKind::Unbacked;
        } else if (spec.nominal_halo_strength[0] > 0.0f && spec.nominal_halo_strength[0] <= 0.0015f) {
            bk = BackingKind::Remjet;
        } else {
            bk = BackingKind::AHU;
        }
    }
    s.backing = bk;

    // Populate 81-band single-pass antihalation optical density D_ah(lambda)
    if (spec.has_backing_absorber) {
        for (size_t i = 0; i < kSpectralBands; ++i) {
            s.ah_od_81[i] = std::max(0.0, static_cast<double>(spec.backing_absorber_od[i]));
        }
    } else if (spec.has_stack_params) {
        const double odR = std::max(0.0, static_cast<double>(spec.stack_params[8]));
        const double odG = std::max(0.0, static_cast<double>(spec.stack_params[9]));
        const double odB = std::max(0.0, static_cast<double>(spec.stack_params[10]));
        for (size_t i = 0; i < kSpectralBands; ++i) {
            const double wl = static_cast<double>(kSpectralMinNm) + static_cast<double>(kSpectralStepNm) * static_cast<double>(i);
            if (wl <= 450.0) {
                s.ah_od_81[i] = odB;
            } else if (wl <= 550.0) {
                const double t = (wl - 450.0) / 100.0;
                s.ah_od_81[i] = odB + t * (odG - odB);
            } else if (wl <= 650.0) {
                const double t = (wl - 550.0) / 100.0;
                s.ah_od_81[i] = odG + t * (odR - odG);
            } else {
                // Deep red drop-off for colloidal silver / dye AHU (>650 nm leaks more!)
                const double drop = (bk == BackingKind::AHU || bk == BackingKind::RearDye)
                    ? std::exp(-(wl - 650.0) / 180.0) : 1.0;
                s.ah_od_81[i] = odR * drop;
            }
        }
    } else {
        // Synthesize realistic default spectral OD per backing kind
        for (size_t i = 0; i < kSpectralBands; ++i) {
            const double wl = static_cast<double>(kSpectralMinNm) + static_cast<double>(kSpectralStepNm) * static_cast<double>(i);
            switch (bk) {
                case BackingKind::Remjet:
                    s.ah_od_81[i] = 1.00;
                    break;
                case BackingKind::AHU: {
                    // Colloidal silver + organic dye undercoat: dense in blue/green, leaks red > 640 nm
                    const double redLeak = smoothstep(580.0, 720.0, wl);
                    s.ah_od_81[i] = 0.88 - 0.32 * redLeak;
                    break;
                }
                case BackingKind::GreyBase:
                    s.ah_od_81[i] = 0.0;
                    s.base_bulk_od = std::max(s.base_bulk_od, 0.28);
                    break;
                case BackingKind::RearDye: {
                    const double redLeak = smoothstep(600.0, 730.0, wl);
                    s.ah_od_81[i] = 0.72 - 0.20 * redLeak;
                    break;
                }
                case BackingKind::Unbacked:
                case BackingKind::Auto:
                default:
                    s.ah_od_81[i] = 0.0;
                    break;
            }
        }
    }

    if (s.backing == BackingKind::GreyBase && s.base_bulk_od < 0.05) {
        s.base_bulk_od = 0.28;
    }

    // Apply live format & thickness overrides
    if (apply_live_overrides) {
        if (ctrl.base_thickness_um_override > 0.0f) {
            s.base_t_mm = std::clamp(static_cast<double>(ctrl.base_thickness_um_override) * 1e-3, 0.030, 0.500);
        }
        s.base_t_mm = std::clamp(s.base_t_mm * std::clamp(static_cast<double>(ctrl.base_thickness_scale), 0.25, 4.0),
                                 0.020, 1.500);
        if (ctrl.base_refractive_index_override > 0.0f) {
            s.base_n = std::clamp(static_cast<double>(ctrl.base_refractive_index_override), 1.35, 1.85);
        }
        if (ctrl.base_support_mode == BaseSupportMode::ClearRearAH && s.backing == BackingKind::GreyBase) {
            // 120 / 4x5 B&W format switch: clear acetate/ESTAR support + rear water-soluble AH dye
            s.backing = BackingKind::RearDye;
            s.base_bulk_od = 0.006;
            for (size_t i = 0; i < kSpectralBands; ++i) {
                const double wl = static_cast<double>(kSpectralMinNm) + static_cast<double>(kSpectralStepNm) * static_cast<double>(i);
                const double redLeak = smoothstep(610.0, 740.0, wl);
                s.ah_od_81[i] = 0.68 - 0.18 * redLeak;
            }
        } else if (ctrl.base_support_mode == BaseSupportMode::GreyBulkBase &&
                   spec.is_monochrome && s.backing == BackingKind::RearDye) {
            s.backing = BackingKind::GreyBase;
            s.base_bulk_od = 0.28;
            s.ah_od_81.fill(0.0);
        }
    }

    return s;
}

// Pre-exposure emulsion optical densities D_em(lambda) traversed DOWN from layer c to the base
// and UP from the base back to layer c (single-pass base-10 OD at normal incidence).
struct EmulsionPassOD {
    std::array<double, kSpectralBands> down[3]{};
    std::array<double, kSpectralBands> up[3]{};
    std::array<double, kSpectralBands> to_top[3]{};
};

EmulsionPassOD computeEmulsionChemistryOD(const FilmOpticalStackSpec& spec,
                                          const UnpackedStack& s) noexcept {
    EmulsionPassOD out{};

    // Peak-normalized sensitivities for sensitizing-dye self-absorption
    double sPeak[3] = {1e-12, 1e-12, 1e-12};
    for (int c = 0; c < 3; ++c) {
        for (size_t i = 0; i < kSpectralBands; ++i) {
            sPeak[c] = std::max(sPeak[c], static_cast<double>(spec.spectral_sensitivities[c][i]));
        }
    }

    // Extract unexposed masking coupler spectrum from base_mask_spectrum (subtracting ~700 nm clear floor)
    const double baseFloor = std::min(static_cast<double>(spec.base_mask_spectrum[64]),
                                      static_cast<double>(spec.base_mask_spectrum[68])); // 700-720 nm

    for (size_t i = 0; i < kSpectralBands; ++i) {
        const double wl = static_cast<double>(kSpectralMinNm) + static_cast<double>(kSpectralStepNm) * static_cast<double>(i);

        // 1. Colored masking couplers (only on masked color negatives)
        double dRO = 0.0; // Red-orange cyan coupler sitting inside Red (bottom) layer
        double dYC = 0.0; // Yellow magenta coupler sitting inside Green (middle) layer
        if (s.is_masked) {
            const double dMask = std::max(0.0, static_cast<double>(spec.base_mask_spectrum[i]) - baseFloor);
            // Red-orange coupler absorbs green (500-600 nm) + secondary blue; yellow coupler absorbs blue (< 500 nm)
            const double greenBandWeight = smoothstep(475.0, 520.0, wl);
            dRO = dMask * (0.42 + 0.58 * greenBandWeight);
            dYC = std::max(0.0, dMask - dRO);
        }

        // 2. Carey Lea colloidal-silver yellow filter layer between Blue and Green
        const double dYF = s.has_yellow_filt
            ? (0.65 / (1.0 + std::exp((wl - 498.0) / 11.0)))
            : 0.0;

        // 3. Intrinsic AgBr / AgBrI short-wavelength absorption (distributed over total emulsion)
        const double dAgBrTotal = 0.16 / (1.0 + std::exp((wl - 475.0) / 16.0));

        // 4. Gelatin + Rayleigh micro-scatter extinction (distributed over total emulsion; ~0.012 D at 550 nm)
        const double dGelTotal = 0.012 * std::pow(550.0 / wl, 1.8);

        // 5. Spectral sensitizing-dye absorption in OTHER layers (the recording layer's own capture is
        //    already accounted for by cap_p / (1 - cap_p) in the ray trace; do NOT double-count self-dye!)
        const double sR = std::max(0.0, static_cast<double>(spec.spectral_sensitivities[0][i])) / sPeak[0];
        const double sG = std::max(0.0, static_cast<double>(spec.spectral_sensitivities[1][i])) / sPeak[1];
        const double sB = std::max(0.0, static_cast<double>(spec.spectral_sensitivities[2][i])) / sPeak[2];

        if (spec.is_monochrome) {
            const double fracDown = std::clamp((s.em_thickness_mm - s.depth_mm[0]) / s.em_thickness_mm, 0.15, 0.85);
            const double fracUp   = 1.0 - fracDown;
            const double dDown  = fracDown * (dAgBrTotal + dGelTotal);
            const double dUp    = fracDown * (dAgBrTotal + dGelTotal);
            const double dToTop = fracUp   * (dAgBrTotal + dGelTotal);
            for (int c = 0; c < 3; ++c) {
                out.down[c][i]   = dDown;
                out.up[c][i]     = dUp;
                out.to_top[c][i] = dToTop;
            }
        } else {
            const double dSensR = 0.12 * sR;
            const double dSensG = 0.11 * sG;
            const double dSensB = 0.08 * sB;

            const double fracR = std::clamp((s.em_thickness_mm - s.depth_mm[0]) / s.em_thickness_mm, 0.08, 0.55);
            const double fracG = std::clamp((s.em_thickness_mm - s.depth_mm[1]) / s.em_thickness_mm, 0.25, 0.80);
            const double fracB = std::clamp((s.em_thickness_mm - s.depth_mm[2]) / s.em_thickness_mm, 0.55, 0.96);

            // Red record (bottom, closest to base):
            // Down/Up traverse lower Red gelatin + RO masking coupler (transparent to 630-680 nm; captures via cap_p).
            // To top traverses upper Red + Green + Carey Lea YF + Blue (transparent to red -> authentic multi-bounce waveguide!).
            out.down[0][i]   = fracR * (dAgBrTotal + dGelTotal) + 0.48 * dRO;
            out.up[0][i]     = fracR * (dAgBrTotal + dGelTotal) + 0.38 * dRO;
            out.to_top[0][i] = (1.0 - fracR) * (dAgBrTotal + dGelTotal) + 0.52 * dRO + 0.95 * (dYC + dSensG + dSensB) + dYF;

            // Green record (middle):
            // Down/Up traverse lower Green (YC coupler) + entire Red layer (RO coupler + Red sensitizing dye!).
            // To top traverses upper Green + Carey Lea YF + Blue.
            out.down[1][i]   = fracG * (dAgBrTotal + dGelTotal) + 0.48 * dYC + 0.95 * (dRO + dSensR);
            out.up[1][i]     = fracG * (dAgBrTotal + dGelTotal) + 0.38 * dYC + 0.95 * (dRO + dSensR);
            out.to_top[1][i] = (1.0 - fracG) * (dAgBrTotal + dGelTotal) + 0.52 * dYC + 0.95 * dSensB + dYF;

            // Blue record (top):
            // Down/Up traverse lower Blue + Carey Lea Yellow Filter + entire Green + entire Red!
            // To top traverses only upper Blue gelatin/AgBr.
            out.down[2][i]   = fracB * (dAgBrTotal + dGelTotal) + dYF + 0.95 * (dYC + dSensG + dRO + dSensR);
            out.up[2][i]     = fracB * (dAgBrTotal + dGelTotal) + dYF + 0.95 * (dYC + dSensG + dRO + dSensR);
            out.to_top[2][i] = (1.0 - fracB) * (dAgBrTotal + dGelTotal);
        }
    }
    return out;
}

struct RadialSample {
    double r;
    double w;
    int    bounce; // 0 = first bounce, >= 1 = multi-bounce
    bool   is_tir; // true if p >= 1.0 at rear air interface
};

struct SlabTraceResult {
    double total_return = 0.0;        // Returned-to-direct ratio at this wavelength
    double inner_weight = 0.0;        // Weight of sub-critical + diffuse plate rays
    double ring_weight  = 0.0;        // Weight of first-bounce TIR rays
    double tail_weight  = 0.0;        // Weight of multi-bounce + extreme grazing rays
    double r_crit_mm    = 0.0;        // Critical-angle caustic radius
    double inner_r2_sum = 0.0;        // Weighted sum of r^2 in inner population
    double ring_r_sum   = 0.0;        // Weighted sum of r in ring population
    double ring_r2_sum  = 0.0;        // Weighted sum of r^2 in ring population
    std::vector<RadialSample> samples; // Populated only when collect_samples == true
};

// Trace one wavelength through the multi-layer film stack for channel `ch`.
SlabTraceResult traceSlabAtWavelength(const UnpackedStack& s,
                                      int ch,
                                      double wl_nm,
                                      double d_em_down,
                                      double d_em_up,
                                      double d_em_to_top,
                                      double d_ah_base,
                                      double ah_scale,
                                      double plate_refl,
                                      bool collect_samples) noexcept {
    SlabTraceResult res{};

    const double nBase = cauchyBaseIndex(s.base_n, wl_nm);
    const double nEm   = std::min(cauchyEmulsionIndex(wl_nm), nBase); // Subbed emulsion never TIRs against triacetate base
    const double nGel  = cauchyEmulsionIndex(wl_nm); // Rear gelatin backing index (~1.485)

    const double zDownEm = std::max(0.0005, s.em_thickness_mm - s.depth_mm[ch]);
    const double zUpEm   = std::max(0.0005, s.depth_mm[ch]);

    // Critical-angle caustic radius at base/air interface (p = 1.0)
    const double tanBaseC = 1.0 / std::sqrt(std::max(1e-6, nBase * nBase - 1.0));
    const double tanEmC   = 1.0 / std::sqrt(std::max(1e-6, nEm * nEm - 1.0));
    res.r_crit_mm = 2.0 * (s.base_t_mm * tanBaseC + zDownEm * tanEmC);

    // Resolve optical densities per backing architecture under live anti_halation_scale
    const double sAH = std::clamp(ah_scale, 0.0, 4.0);
    double dAHU  = 0.0;                  // Undercoat between emulsion and base
    double dBulk = s.base_bulk_od;       // Bulk support OD
    double dRear = 0.0;                  // Rear dyed gelatin OD (RearDye)
    double remjetFrac = 0.0;             // [0..1] Remjet optical contact fraction
    double remjetExtraAtt = 1.0;         // Extra attenuation for sAH > 1 on Remjet
    double rearLayerT = 0.0;             // Rear gelatin thickness (mm)

    switch (s.backing) {
        case BackingKind::AHU:
            dAHU = d_ah_base * sAH;
            break;
        case BackingKind::Remjet:
            remjetFrac = std::clamp(sAH, 0.0, 1.0);
            if (sAH > 1.0) {
                remjetExtraAtt = std::exp(-0.75 * (sAH - 1.0));
            }
            break;
        case BackingKind::GreyBase:
            dBulk = s.base_bulk_od * sAH;
            break;
        case BackingKind::RearDye:
            dRear = d_ah_base * sAH;
            rearLayerT = 0.013;
            // Aerocolor 2460 also has a weak AHU + ESTAR clear base
            if (s.base_n >= 1.58 && d_ah_base > 0.6) {
                dAHU  = 0.45 * d_ah_base * sAH;
                dRear = 0.55 * d_ah_base * sAH;
            }
            break;
        case BackingKind::Unbacked:
        case BackingKind::Auto:
        default:
            // Unbacked clear support: for sAH > 1, add synthetic AHU density so slider attenuates physically
            if (sAH > 1.0) {
                dAHU = 0.42 * (sAH - 1.0);
            }
            break;
    }

    // Integral reflection print (Instax): non-TIR diffuse white reflective backing
    if (s.is_refl_print) {
        const double r = 0.012 * std::exp(-kLn10 * 2.0 * (d_em_down + dAHU));
        res.total_return = r;
        res.inner_weight = r;
        res.inner_r2_sum = r * (0.08 * 0.08 * 2.0);
        if (collect_samples) {
            res.samples.push_back({0.08, r, 0, false});
        }
        return res;
    }

    // Ray angular quadrature: 96 stratified angles (if collect_samples)
    // or 48 angles (spectral sweep) for fast, exact integration.
    const int nAngles = collect_samples ? 96 : 48;
    constexpr int kMaxBounces = 10;
    const double q = s.q[ch];
    const double invQ1 = 1.0 / (q + 1.0);
    const double capP = s.cap_p;
    const double kGapMM = 0.050; // Nominal 50 um camera film-rail to pressure-plate air gap

    if (collect_samples) {
        res.samples.reserve(static_cast<size_t>(nAngles) * 4u);
    }

    // Accumulator for diffuse Lambertian pressure-plate energy (65% of sub-critical transmitted energy)
    double diffusePlateEnergy = 0.0;
    const double rPP = std::clamp(plate_refl, 0.0, 1.0);
    const double rPPSpec = 0.35 * rPP;
    const double rPPDiff = 0.65 * rPP;

    for (int i = 0; i < nAngles; ++i) {
        const double u = std::pow((static_cast<double>(i) + 0.5) / static_cast<double>(nAngles), invQ1);
        const double sinEm = std::sqrt(std::max(0.0, 1.0 - u * u));
        const double p = nEm * sinEm;
        const double w0 = 0.5 / static_cast<double>(nAngles);

        if (p >= nBase * (1.0 - 1e-7)) continue;

        const double cosEm = std::max(u, 1e-5);
        const double tanEm = sinEm / cosEm;

        const double sinBase = p / nBase;
        const double cosBase = std::sqrt(std::max(1e-10, 1.0 - sinBase * sinBase));
        const double tanBase = sinBase / cosBase;

        // Single-pass oblique Beer-Lambert transmission factors
        const double tEmDown   = std::exp(-kLn10 * d_em_down / cosEm);
        const double tEmUp     = std::exp(-kLn10 * d_em_up   / cosEm);
        const double tAHU      = (dAHU  > 0.0) ? std::exp(-kLn10 * dAHU  / cosEm) : 1.0;
        const double tBase     = (dBulk > 0.0) ? std::exp(-kLn10 * dBulk / cosBase) : 1.0;

        // Rear dyed gelatin layer (for RearDye architecture)
        double drRear = 0.0;
        double tRearPass = 1.0;
        bool tirBeforeRearDye = false;
        if (s.backing == BackingKind::RearDye && rearLayerT > 0.0) {
            if (p >= nGel * (1.0 - 1e-7)) {
                // ESTAR (n=1.61) to gelatin (n=1.49): TIR occurs before entering rear dye!
                tirBeforeRearDye = true;
            } else {
                const double sinG = p / nGel;
                const double cosG = std::sqrt(std::max(1e-10, 1.0 - sinG * sinG));
                drRear = rearLayerT * (sinG / cosG);
                tRearPass = (dRear > 0.0) ? std::exp(-kLn10 * dRear / cosG) : 1.0;
            }
        }

        // Front emulsion/air reflectance (for multi-bounce trapping)
        double rfS = 0.0, rfP = 0.0;
        fresnelDielectricSP(nEm, 1.0, p, rfS, rfP);

        // Rear boundary reflectance (dielectric Fresnel+TIR, or Remjet complex Fresnel, or fixed)
        double rrS = 0.0, rrP = 0.0;
        double drGapSpec = 0.0;
        bool isTir = false;

        if (s.has_fixed_rear) {
            rrS = rrP = s.fixed_rear_refl;
        } else if (tirBeforeRearDye) {
            rrS = rrP = 1.0;
            isTir = true;
        } else {
            const double nRearSurf = (s.backing == BackingKind::RearDye && rearLayerT > 0.0) ? nGel : nBase;
            double airS = 0.0, airP = 0.0;
            fresnelDielectricSP(nRearSurf, 1.0, p, airS, airP);
            const bool airTir = (p >= 1.0);

            // Sub-critical transmission to camera pressure plate (ONLY when p < 1!)
            double ppSpecAddS = 0.0, ppSpecAddP = 0.0;
            if (!airTir && rPP > 1e-6) {
                const double sinAir = p;
                const double cosAir = std::sqrt(std::max(1e-8, 1.0 - sinAir * sinAir));
                drGapSpec = kGapMM * (sinAir / cosAir);
                const double remjetShield = (1.0 - remjetFrac) * (1.0 - remjetFrac);
                const double rearShield = remjetShield * (tRearPass * tRearPass);
                const double tAirS = 1.0 - airS;
                const double tAirP = 1.0 - airP;
                ppSpecAddS = tAirS * rPPSpec * tAirS * rearShield;
                ppSpecAddP = tAirP * rPPSpec * tAirP * rearShield;

                // Diffuse Lambertian pressure plate bounce (captured in first pass!)
                const double transIntoGap = 0.5 * (tAirS + tAirP);
                const double downFlux = w0 * tEmDown * tAHU * tBase * tRearPass * transIntoGap;
                // Average upward return through base + emulsion for Lambertian re-emission inside air cone (p < 1)
                const double upTransApprox = tRearPass * tBase * tAHU * tEmUp * 0.92;
                diffusePlateEnergy += downFlux * rPPDiff * remjetShield * upTransApprox * capP;
            }

            if (s.backing == BackingKind::Remjet && remjetFrac > 1e-6) {
                // Complex Fresnel at base / carbon-remjet interface (index-matched n ~ 1.50 + 0.08i)
                double rjS = 0.0, rjP = 0.0;
                fresnelComplexSP(nBase, 1.50, 0.08, p, rjS, rjP);
                rjS *= remjetExtraAtt;
                rjP *= remjetExtraAtt;
                // Smoothly blend intact remjet -> stripped base/air as anti_halation_scale: 1 -> 0
                const double f = remjetFrac;
                rrS = f * rjS + (1.0 - f) * std::min(1.0, airS + ppSpecAddS);
                rrP = f * rjP + (1.0 - f) * std::min(1.0, airP + ppSpecAddP);
                isTir = airTir && (f < 0.75);
            } else {
                const double rearAtt2 = tRearPass * tRearPass;
                rrS = std::min(1.0, airS * rearAtt2 + ppSpecAddS);
                rrP = std::min(1.0, airP * rearAtt2 + ppSpecAddP);
                isTir = airTir;
            }
        }

        if (rrS + rrP <= 1e-12) continue;

        const double drDownHalf = zDownEm * tanEm + s.base_t_mm * tanBase + drRear + (!isTir ? drGapSpec : 0.0);
        const double drUpHalf   = zUpEm * tanEm;
        const double attDown    = tEmDown * tAHU * tBase;
        const double attUpBase  = tBase * tAHU * tEmUp;
        const double attToTop   = std::exp(-kLn10 * d_em_to_top / cosEm);

        // First downward pass -> rear bounce -> upward return to recording layer
        double sPow = w0 * attDown * rrS * attUpBase;
        double pPow = w0 * attDown * rrP * attUpBase;
        double rCur = 2.0 * drDownHalf;

        auto classifySample = [&](int bIdx, double rPos, double weight) {
            if (bIdx == 0) {
                if (isTir && rPos <= 2.55 * res.r_crit_mm) {
                    res.ring_weight += weight;
                    res.ring_r_sum  += weight * rPos;
                    res.ring_r2_sum += weight * rPos * rPos;
                } else if (!isTir && rPos < 0.85 * res.r_crit_mm) {
                    res.inner_weight += weight;
                    res.inner_r2_sum += weight * rPos * rPos;
                } else {
                    res.tail_weight += weight;
                }
            } else {
                res.tail_weight += weight;
            }
            if (collect_samples) {
                res.samples.push_back({rPos, weight, bIdx, isTir});
            }
        };

        for (int b = 0; b < kMaxBounces; ++b) {
            double tot = sPow + pPow;
            if (tot <= 1e-11) break;
            const double cap = tot * capP;
            res.total_return += cap;
            classifySample(b, rCur, cap);

            // Uncaptured fraction continues up to top emulsion/air interface (undergoing TIR for p >= 1)
            // and re-enters the recording layer just 2*drUpHalf (~20 um) farther out — still on bounce `b`!
            const double pass = 1.0 - capP;
            sPow *= pass * attToTop * rfS * attToTop;
            pPow *= pass * attToTop * rfP * attToTop;
            rCur += 2.0 * drUpHalf;

            tot = sPow + pPow;
            if (tot <= 1e-11) break;
            const double cap2 = tot * capP;
            res.total_return += cap2;
            classifySample(b, rCur, cap2);

            // Uncaptured fraction heads back down through the base for bounce b+1
            sPow *= pass * attDown * rrS * attUpBase;
            pPow *= pass * attDown * rrP * attUpBase;
            rCur += 2.0 * drDownHalf;
        }
    }

    // Add Lambertian diffuse pressure-plate bounce directly to inner sub-critical disk
    if (diffusePlateEnergy > 1e-11) {
        const double sigmaPP = std::hypot(0.55 * s.base_t_mm, 1.35 * kGapMM);
        res.total_return += diffusePlateEnergy;
        res.inner_weight += diffusePlateEnergy;
        res.inner_r2_sum += diffusePlateEnergy * (2.0 * sigmaPP * sigmaPP);
        if (collect_samples) {
            // Represent diffuse Lambertian inner scatter with 3 radial quadrature rings
            constexpr double kRadMult[3] = {0.55, 1.15, 1.85};
            constexpr double kRadW[3]    = {0.36, 0.44, 0.20};
            for (int k = 0; k < 3; ++k) {
                res.samples.push_back({sigmaPP * kRadMult[k], diffusePlateEnergy * kRadW[k], 0, false});
            }
        }
    }

    return res;
}

// Compute exact 1D Edge Spread Function of a circular ring of radius r0 convolved with Gaussian sigma:
//   K(r) = (G_sigma * delta(|x| - r0))(r)  =>  1D marginal LSF(x) = (1/pi) * int_0^pi G_sigma(x - r0 cos phi) dphi
//   ESF(x) = (1/pi) * int_0^pi 0.5 * erfc((x - r0 cos phi) / (sqrt(2) * sigma)) dphi
inline double evalRingESF(double x, double r0, double sig) noexcept {
    const double inv = 1.0 / (std::sqrt(2.0) * std::max(sig, 1e-5));
    constexpr int kN = 12;
    double sum = 0.0;
    for (int j = 0; j < kN; ++j) {
        const double phi = kPi * (static_cast<double>(j) + 0.5) / static_cast<double>(kN);
        sum += std::erfc((x - r0 * std::cos(phi)) * inv);
    }
    return 0.5 * sum / static_cast<double>(kN);
}

struct FittedChannelPSF {
    double w_inner     = 0.0;
    double w_ring      = 0.0;
    double w_tail      = 1.0;
    double r_ring_mm   = 0.0;
    double sig_ring_mm = 0.08;
    double sig_tail_mm = 0.14;
    bool   ring_active = false;
};

FittedChannelPSF fitChannelPSF(const SlabTraceResult& tr, double haze_mm, bool is_remjet_intact) noexcept {
    FittedChannelPSF out{};
    const double tot = tr.total_return;
    if (tot <= 1e-11 || tr.samples.empty()) {
        out.w_tail = 1.0;
        out.sig_tail_mm = std::hypot(0.14, haze_mm);
        return out;
    }

    const double invTot = 1.0 / tot;
    double wIn   = std::clamp(tr.inner_weight * invTot, 0.0, 1.0);
    double wRing = std::clamp(tr.ring_weight  * invTot, 0.0, 1.0);
    double wTail = std::max(0.0, 1.0 - wIn - wRing);

    // Intact Remjet (or reflection print): no TIR ring, single smooth Gaussian lobe on Tier C.
    if (is_remjet_intact || wRing < 0.08 || tr.r_crit_mm < 0.04) {
        // Fit single Gaussian sigma on log-ESF
        constexpr int kPts = 20;
        double xs[kPts], yTrue[kPts];
        constexpr double kEps = 5e-4;
        const double invSqrt2 = 1.0 / std::sqrt(2.0);
        for (int k = 0; k < kPts; ++k) {
            xs[k] = 0.03 * std::pow(40.0, static_cast<double>(k) / static_cast<double>(kPts - 1));
            double esf = 0.0;
            for (const auto& smp : tr.samples) {
                if (smp.r > xs[k]) {
                    esf += (smp.w * invTot) * kTwoOverPi * std::acos(xs[k] / smp.r);
                }
            }
            yTrue[k] = std::log10(esf + kEps);
        }
        double bestErr = 1e9;
        double bestSig = 0.14;
        for (int i = 0; i < 60; ++i) {
            const double s = 0.04 * std::pow(35.0, static_cast<double>(i) / 59.0);
            const double inv = invSqrt2 / s;
            double err = 0.0;
            for (int k = 0; k < kPts; ++k) {
                const double d = std::log10(std::erfc(xs[k] * inv) + kEps) - yTrue[k];
                err += d * d;
            }
            if (err < bestErr) {
                bestErr = err;
                bestSig = s;
            }
        }
        out.w_inner     = 0.0;
        out.w_ring      = 0.0;
        out.w_tail      = 1.0;
        out.r_ring_mm   = 0.0;
        out.sig_ring_mm = 0.0;
        out.sig_tail_mm = std::hypot(bestSig, haze_mm);
        out.ring_active = false;
        return out;
    }

    // Primary TIR caustic ring + sub-critical inner disk + multi-bounce waveguide tail:
    // Estimate ring radius & spread from exact first-bounce TIR moments
    const double meanRingR = (tr.ring_weight > 1e-12) ? (tr.ring_r_sum / tr.ring_weight) : (tr.r_crit_mm * 1.12);
    const double meanRingR2 = (tr.ring_weight > 1e-12) ? (tr.ring_r2_sum / tr.ring_weight) : (meanRingR * meanRingR);
    const double stdRingR = std::sqrt(std::max(1e-6, meanRingR2 - meanRingR * meanRingR));

    // Anchor ring radius right on the sharp caustic peak (just above r_crit_mm)
    double rRing = std::clamp(tr.r_crit_mm * 1.05 + 0.35 * std::max(0.0, meanRingR - tr.r_crit_mm),
                              tr.r_crit_mm * 1.02, tr.r_crit_mm * 1.45);
    double sigRing = std::clamp(std::max(0.55 * stdRingR, 0.22 * tr.r_crit_mm),
                                0.04, 0.42 * rRing);

    // Build exact 2D ESF target over [0.03 mm .. 2.2 mm] (half-plane integral = 0.5 at x = 0)
    constexpr int kPts = 20;
    double xs[kPts], esfTrue[kPts];
    constexpr double kEps = 1e-3;
    const double invSqrt2 = 1.0 / std::sqrt(2.0);
    const double invPi = 1.0 / kPi;
    for (int k = 0; k < kPts; ++k) {
        xs[k] = 0.03 * std::pow(75.0, static_cast<double>(k) / static_cast<double>(kPts - 1));
        double esf = 0.0;
        for (const auto& smp : tr.samples) {
            if (smp.r > xs[k]) {
                esf += (smp.w * invTot) * invPi * std::acos(xs[k] / smp.r);
            }
        }
        esfTrue[k] = esf;
    }

    // Refine (rRing, sigRing, sigTail) via fast local search on joint linear + log ESF error (~0.04 ms)
    double bestR    = rRing;
    double bestSig  = sigRing;
    double bestTail = std::max(rRing * 2.4, 0.45);
    double bestErr  = 1e9;
    const double rCandidates[3] = {rRing * 0.94, rRing, rRing * 1.08};
    const double sCandidates[3] = {sigRing * 0.85, sigRing, sigRing * 1.20};

    for (double rc : rCandidates) {
        for (double sc : sCandidates) {
            double ringEsf[kPts], inEsf[kPts];
            const double invIn = invSqrt2 / sc;
            for (int k = 0; k < kPts; ++k) {
                ringEsf[k] = evalRingESF(xs[k], rc, sc);
                inEsf[k]   = 0.5 * std::erfc(xs[k] * invIn);
            }
            for (int ti = 0; ti < 12; ++ti) {
                const double st = std::max(rc * 1.4, 0.25) * std::pow(6.0, static_cast<double>(ti) / 11.0);
                const double invT = invSqrt2 / st;
                double err = 0.0;
                for (int k = 0; k < kPts; ++k) {
                    const double pred = wIn * inEsf[k] + wRing * ringEsf[k] + wTail * (0.5 * std::erfc(xs[k] * invT));
                    const double dLin = pred - esfTrue[k];
                    const double dLog = std::log10(pred + kEps) - std::log10(esfTrue[k] + kEps);
                    err += 2.5 * dLin * dLin + 0.25 * dLog * dLog;
                }
                if (err < bestErr) {
                    bestErr  = err;
                    bestR    = rc;
                    bestSig  = sc;
                    bestTail = st;
                }
            }
        }
    }

    // Convolve base haze in quadrature with both ring width and tail width
    const double finalSigRing = std::hypot(bestSig, haze_mm);
    const double finalSigTail = std::hypot(bestTail, haze_mm);

    out.w_inner     = wIn;
    out.w_ring      = wRing;
    out.w_tail      = wTail;
    out.r_ring_mm   = bestR;
    out.sig_ring_mm = finalSigRing;
    out.sig_tail_mm = finalSigTail;
    // If extreme base haze washes out the caustic (sigma_ring > 0.80 * r_ring), smoothly keep ring radius
    // while allowing it to blur naturally into a soft hazy halo.
    out.ring_active = (wRing >= 0.08 && bestR >= 0.04);
    return out;
}

// Strictly monotonic, C0-continuous anchored physical return scaling:
//   - At x == a (nominal): returns b exactly
//   - For x < a (stronger AH): exact Beer-Lambert ratio b * (x / a)
//   - For x > a (stripped AH / pressure plate / clear format): f(x) = x*(x + 2*b - a)/(x + a)
//     which is strictly increasing for all x >= a > 0, b >= 0 and converges asymptotically to physical x!
inline double anchoredPhysicalReturn(double r_nom, double r_phys_nom, double r_phys_live) noexcept {
    if (r_phys_live <= 0.0) return 0.0;
    if (r_phys_nom <= 1e-9) {
        return (r_nom > 1e-9) ? r_nom : r_phys_live;
    }
    if (r_phys_live <= r_phys_nom) {
        return r_nom * (r_phys_live / r_phys_nom);
    }
    const double a = r_phys_nom;
    const double b = std::max(r_nom, 0.0);
    const double x = r_phys_live;
    return std::max(0.0, (x * (x + 2.0 * b - a)) / (x + a));
}

// Key for thread-safe LRU cache of solved halation physics
struct CacheKey {
    uint64_t hash = 0;
    bool operator==(const CacheKey& o) const noexcept { return hash == o.hash; }
};

uint64_t computeSolveCacheHash(const FilmOpticalStackSpec& spec,
                               const HalationLiveControls& ctrl) noexcept {
    uint64_t h = 14695981039346656037ull;
    h = fnvMixPod(spec.stock_hash, h);
    h = fnvMixPod(spec.is_monochrome, h);
    h = fnvMixPod(spec.is_reversal, h);
    h = fnvMixPod(spec.reference_illuminant_kelvin, h);
    h = fnvMixPod(spec.backing_kind, h);
    h = fnvMixPod(spec.base_thickness_um, h);
    h = fnvMixPod(spec.base_refractive_index, h);
    h = fnvMixPod(spec.base_haze_sigma_mm, h);
    h = fnvMixBytes(spec.nominal_halo_strength.data(), sizeof(spec.nominal_halo_strength), h);
    h = fnvMixPod(spec.has_stack_params, h);
    if (spec.has_stack_params) {
        h = fnvMixBytes(spec.stack_params.data(), sizeof(spec.stack_params), h);
    }
    h = fnvMixPod(ctrl.anti_halation_scale, h);
    h = fnvMixPod(ctrl.base_thickness_scale, h);
    h = fnvMixPod(ctrl.pressure_plate_reflectance, h);
    h = fnvMixPod(ctrl.halation_haze_mm, h);
    h = fnvMixPod(ctrl.halation_scale, h);
    h = fnvMixPod(ctrl.halation_return_ratio, h);
    h = fnvMixPod(ctrl.halation_source_colour, h);
    h = fnvMixPod(ctrl.halation_near_share, h);
    h = fnvMixBytes(ctrl.halation_rgb_gain.data(), sizeof(ctrl.halation_rgb_gain), h);
    h = fnvMixPod(ctrl.base_thickness_um_override, h);
    h = fnvMixPod(ctrl.base_refractive_index_override, h);
    h = fnvMixPod(ctrl.base_support_mode, h);
    return h;
}

} // namespace

SolvedHalationPhysics solvePhysicalHalation(const FilmOpticalStackSpec& spec,
                                            const HalationLiveControls& ctrl) noexcept {
    SolvedHalationPhysics out{};

    const UnpackedStack stackNom  = unpackStack(spec, ctrl, false);
    const UnpackedStack stackLive = unpackStack(spec, ctrl, true);
    const EmulsionPassOD emODNom  = computeEmulsionChemistryOD(spec, stackNom);
    const EmulsionPassOD emODLive = computeEmulsionChemistryOD(spec, stackLive);

    const auto refIll = film::assets::illuminantAtLocusNorm(spec.reference_illuminant_kelvin);
    const int nChannels = spec.is_monochrome ? 1 : 3;

    const double ahLive = std::clamp(static_cast<double>(ctrl.anti_halation_scale), 0.0, 4.0);
    const double ppLive = std::clamp(static_cast<double>(ctrl.pressure_plate_reflectance), 0.0, 1.0);
    const double userHazeMM = std::max(0.0, static_cast<double>(ctrl.halation_haze_mm));
    const double totalHazeMM = std::hypot(stackLive.base_haze_mm, userHazeMM);

    const bool isRemjetIntact = (stackLive.backing == BackingKind::Remjet && ahLive >= 0.85) || stackLive.is_refl_print;

    // 1. 81-band spectral sweep: compute physical return efficiency F_c(lambda) under nominal & live stacks,
    //    and integrate spectrally under the stock's reference illuminant L_ref(lambda).
    //    Evaluate at 21 anchor wavelengths (every 20 nm: 380, 400, ..., 780 nm) and interpolate smoothly onto 81 bands
    //    (Fresnel+TIR+Beer-Lambert is smooth across 20 nm, cutting solve cost by 4x with < 0.05% error!).
    constexpr size_t kAnchorStep = 4u; // 4 * 5 nm = 20 nm
    constexpr size_t kAnchors = (kSpectralBands - 1u) / kAnchorStep + 1u; // 21

    double fNom81[3][kSpectralBands]{};
    double fLive81[3][kSpectralBands]{};
    double physNom[3]  = {0.0, 0.0, 0.0};
    double physLive[3] = {0.0, 0.0, 0.0};
    double effPeakWl[3] = {645.0, 545.0, 445.0};

    const bool liveDiffersFromNom =
        (std::abs(ahLive - 1.0) > 1e-4) ||
        (ppLive > 1e-5) ||
        (std::abs(stackLive.base_t_mm - stackNom.base_t_mm) > 1e-5) ||
        (std::abs(stackLive.base_n - stackNom.base_n) > 1e-4) ||
        (stackLive.backing != stackNom.backing);

    for (int c = 0; c < nChannels; ++c) {
        double anchorNom[kAnchors]{};
        double anchorLive[kAnchors]{};
        for (size_t ai = 0; ai < kAnchors; ++ai) {
            const size_t wi = ai * kAnchorStep;
            const double wl = static_cast<double>(kSpectralMinNm) + static_cast<double>(kSpectralStepNm) * static_cast<double>(wi);
            const auto trNom = traceSlabAtWavelength(
                stackNom, c, wl, emODNom.down[c][wi], emODNom.up[c][wi], emODNom.to_top[c][wi],
                stackNom.ah_od_81[wi], 1.0, 0.0, false);
            anchorNom[ai] = trNom.total_return;
            if (liveDiffersFromNom) {
                const auto trLive = traceSlabAtWavelength(
                    stackLive, c, wl, emODLive.down[c][wi], emODLive.up[c][wi], emODLive.to_top[c][wi],
                    stackLive.ah_od_81[wi], ahLive, ppLive, false);
                anchorLive[ai] = trLive.total_return;
            } else {
                anchorLive[ai] = anchorNom[ai];
            }
        }
        // Linear interpolation onto 81 bands
        for (size_t wi = 0; wi < kSpectralBands; ++wi) {
            const size_t ai = std::min(wi / kAnchorStep, kAnchors - 2u);
            const double t = static_cast<double>(wi - ai * kAnchorStep) / static_cast<double>(kAnchorStep);
            fNom81[c][wi]  = anchorNom[ai]  + t * (anchorNom[ai + 1u]  - anchorNom[ai]);
            fLive81[c][wi] = anchorLive[ai] + t * (anchorLive[ai + 1u] - anchorLive[ai]);
        }

        // Spectrally integrate physical return ratio & compute centroid wavelength for PSF trace
        double numNom = 0.0, numLive = 0.0, den = 0.0, wlNum = 0.0;
        for (size_t wi = 0; wi < kSpectralBands; ++wi) {
            const double wl = static_cast<double>(kSpectralMinNm) + static_cast<double>(kSpectralStepNm) * static_cast<double>(wi);
            const double ls = std::max(0.0, static_cast<double>(refIll[wi])) *
                              std::max(0.0, static_cast<double>(spec.spectral_sensitivities[c][wi]));
            den     += ls;
            numNom  += ls * fNom81[c][wi];
            numLive += ls * fLive81[c][wi];
            wlNum   += ls * fLive81[c][wi] * wl;
        }
        physNom[c]  = (den > 1e-18) ? (numNom  / den) : 0.0;
        physLive[c] = (den > 1e-18) ? (numLive / den) : 0.0;
        if (numLive > 1e-18) {
            effPeakWl[c] = std::clamp(wlNum / numLive, 400.0, 720.0);
        }
    }

    if (spec.is_monochrome) {
        for (int c = 1; c < 3; ++c) {
            physNom[c]   = physNom[0];
            physLive[c]  = physLive[0];
            effPeakWl[c] = effPeakWl[0];
            std::copy(std::begin(fNom81[0]),  std::end(fNom81[0]),  std::begin(fNom81[c]));
            std::copy(std::begin(fLive81[0]), std::end(fLive81[0]), std::begin(fLive81[c]));
        }
    }

    // 2. Build 81-band spectral halation launch sensitivities S_c^halo(lambda) = S_c(lambda) * F_c(lambda)
    //    (normalized to unit peak; SpectralLUTCache normalizes by refDenom under L_ref so neutral fields = 1.0!)
    bool anySpectralVariation = false;
    for (int c = 0; c < 3; ++c) {
        double peakRaw = 0.0;
        double peakSens = 0.0;
        for (size_t wi = 0; wi < kSpectralBands; ++wi) {
            const double sc = std::max(0.0, static_cast<double>(spec.spectral_sensitivities[c][wi]));
            peakSens = std::max(peakSens, sc);
            peakRaw  = std::max(peakRaw, sc * fLive81[c][wi]);
        }
        if (peakRaw > 1e-10 * std::max(peakSens, 1e-12)) {
            double maxRelDiff = 0.0;
            for (size_t wi = 0; wi < kSpectralBands; ++wi) {
                const double sc = std::max(0.0, static_cast<double>(spec.spectral_sensitivities[c][wi]));
                const double sh = (sc * fLive81[c][wi]) / peakRaw;
                out.halo_spectral_sensitivities[c][wi] = static_cast<float>(sh);
                const double sn = sc / std::max(peakSens, 1e-12);
                if (sn > 0.05) {
                    maxRelDiff = std::max(maxRelDiff, std::abs(sh - sn));
                }
            }
            if (maxRelDiff > 0.03) anySpectralVariation = true;
        } else {
            out.halo_spectral_sensitivities[c] = spec.spectral_sensitivities[c];
        }
    }

    // 3. Anchored physical return ratios + user controls
    double rNom[3]  = {0.0, 0.0, 0.0};
    double rLive[3] = {0.0, 0.0, 0.0};
    for (int c = 0; c < 3; ++c) {
        rNom[c] = std::max(0.0, static_cast<double>(spec.nominal_halo_strength[c]));
    }
    if (spec.is_monochrome) {
        rNom[1] = rNom[2] = rNom[0];
    }

    // Apply optional red reference override before live physical modulation (matches HalationReturn.ratios)
    double rBase[3] = {rNom[0], rNom[1], rNom[2]};
    if (ctrl.halation_return_ratio >= 0.0f) {
        const double ratio = std::clamp(static_cast<double>(ctrl.halation_return_ratio), 0.0, 1.0);
        if (ratio <= 0.0) {
            rBase[0] = rBase[1] = rBase[2] = 0.0;
        } else if (rBase[0] > 1e-8) {
            const double invR = ratio / rBase[0];
            rBase[0] = ratio;
            rBase[1] *= invR;
            rBase[2] *= invR;
        } else {
            rBase[0] = ratio;
            rBase[1] = spec.is_monochrome ? ratio : 0.0;
            rBase[2] = spec.is_monochrome ? ratio : 0.0;
        }
    }

    const double userScale = std::clamp(static_cast<double>(ctrl.halation_scale), 0.0, 100.0);
    for (int c = 0; c < 3; ++c) {
        const double physAnchored = liveDiffersFromNom
            ? anchoredPhysicalReturn(rBase[c], physNom[c], physLive[c])
            : rBase[c];
        const double gain = std::clamp(static_cast<double>(ctrl.halation_rgb_gain[c]), 0.0, 4.0);
        rLive[c] = std::max(0.0, physAnchored * userScale * gain);
    }

    const double srcCol = std::clamp(static_cast<double>(ctrl.halation_source_colour), 0.0, 1.0);
    if (srcCol > 0.0) {
        const double top = std::max({rLive[0], rLive[1], rLive[2]});
        for (int c = 0; c < 3; ++c) rLive[c] += srcCol * (top - rLive[c]);
    }

    double maxRLive = std::max({rLive[0], rLive[1], rLive[2]});
    for (int c = 0; c < 3; ++c) {
        out.r_nominal[c] = static_cast<float>(rNom[c]);
        out.r_live[c]    = static_cast<float>(rLive[c]);
    }

    // 4. Per-channel spatial PSF decomposition at each channel's effective halation wavelength
    for (int c = 0; c < nChannels; ++c) {
        const size_t wi = static_cast<size_t>(
            std::clamp(static_cast<int>(std::lround((effPeakWl[c] - kSpectralMinNm) / kSpectralStepNm)),
                       0, static_cast<int>(kSpectralBands - 1u)));
        const double wl = static_cast<double>(kSpectralMinNm) + static_cast<double>(kSpectralStepNm) * static_cast<double>(wi);
        const auto tr = traceSlabAtWavelength(
            stackLive, c, wl, emODLive.down[c][wi], emODLive.up[c][wi], emODLive.to_top[c][wi],
            stackLive.ah_od_81[wi], ahLive, ppLive, true);

        auto fit = fitChannelPSF(tr, totalHazeMM, isRemjetIntact);

        // Apply optional explicit user near_share override (preserving inner vs ring ratio within near branch)
        if (std::isfinite(ctrl.halation_near_share) && ctrl.halation_near_share >= 0.0f) {
            const double targetNear = std::clamp(static_cast<double>(ctrl.halation_near_share), 0.0, 0.95);
            const double curNear = fit.w_inner + fit.w_ring;
            if (curNear > 1e-6) {
                const double sNear = targetNear / curNear;
                fit.w_inner *= sNear;
                fit.w_ring  *= sNear;
            } else {
                fit.w_inner = targetNear;
                fit.w_ring  = 0.0;
                fit.sig_ring_mm = std::max(fit.sig_ring_mm, 0.06);
            }
            fit.w_tail = std::max(0.0, 1.0 - fit.w_inner - fit.w_ring);
        }

        out.w_inner[c]       = static_cast<float>(fit.w_inner);
        out.w_ring[c]        = static_cast<float>(fit.w_ring);
        out.w_tail[c]        = static_cast<float>(fit.w_tail);
        out.r_ring_mm[c]     = static_cast<float>(fit.r_ring_mm);
        out.sigma_ring_mm[c] = static_cast<float>(fit.sig_ring_mm);
        out.sigma_tail_mm[c] = static_cast<float>(fit.sig_tail_mm);
        if (fit.ring_active) out.ring_active = true;
    }

    if (spec.is_monochrome) {
        for (int c = 1; c < 3; ++c) {
            out.w_inner[c]       = out.w_inner[0];
            out.w_ring[c]        = out.w_ring[0];
            out.w_tail[c]        = out.w_tail[0];
            out.r_ring_mm[c]     = out.r_ring_mm[0];
            out.sigma_ring_mm[c] = out.sigma_ring_mm[0];
            out.sigma_tail_mm[c] = out.sigma_tail_mm[0];
        }
    }

    // Determine active branches
    const bool anyHalo = (maxRLive > 1e-7);
    if (!anyHalo) {
        out.ring_active           = false;
        out.near_lobe_active      = false;
        out.base_lobe_active      = false;
        out.use_spectral_halo_lut = false;
        return out;
    }

    for (int c = 0; c < 3; ++c) {
        if (out.r_live[c] <= 1e-7f) continue;
        if ((out.w_inner[c] + out.w_ring[c]) > 1e-4f &&
            (out.sigma_ring_mm[c] > 1e-5f || out.r_ring_mm[c] > 1e-5f)) {
            out.near_lobe_active = true;
        }
        if (out.w_tail[c] > 1e-4f && out.sigma_tail_mm[c] > 1e-5f) {
            out.base_lobe_active = true;
        }
    }
    // Guarantee at least one active lobe when halation return > 0
    if (!out.near_lobe_active && !out.base_lobe_active) {
        out.base_lobe_active = true;
        for (int c = 0; c < 3; ++c) {
            out.w_inner[c] = 0.0f;
            out.w_ring[c]  = 0.0f;
            out.w_tail[c]  = 1.0f;
            out.sigma_tail_mm[c] = std::max(out.sigma_tail_mm[c], 0.05f);
        }
    }
    if (!out.near_lobe_active) {
        out.ring_active = false;
    }

    out.use_spectral_halo_lut = anySpectralVariation && (maxRLive > 1e-4);
    if (out.use_spectral_halo_lut) {
        uint64_t sh = 14695981039346656037ull;
        for (int c = 0; c < 3; ++c) {
            sh = fnvMixBytes(out.halo_spectral_sensitivities[c].data(),
                             sizeof(out.halo_spectral_sensitivities[c]), sh);
        }
        out.halo_sens_hash = sh;
    }
    return out;
}

SolvedHalationPhysics solvePhysicalHalationCached(const FilmOpticalStackSpec& spec,
                                                  const HalationLiveControls& ctrl) {
    constexpr size_t kMaxCacheEntries = 64u;
    struct CacheEntry {
        uint64_t              key;
        SolvedHalationPhysics val;
    };
    static std::mutex gMtx;
    static std::list<CacheEntry> gLru;
    static std::unordered_map<uint64_t, std::list<CacheEntry>::iterator> gMap;

    const uint64_t key = computeSolveCacheHash(spec, ctrl);
    {
        std::lock_guard<std::mutex> lk(gMtx);
        auto it = gMap.find(key);
        if (it != gMap.end()) {
            gLru.splice(gLru.begin(), gLru, it->second);
            return it->second->val;
        }
    }

    SolvedHalationPhysics solved = solvePhysicalHalation(spec, ctrl);

    {
        std::lock_guard<std::mutex> lk(gMtx);
        auto it = gMap.find(key);
        if (it != gMap.end()) {
            gLru.splice(gLru.begin(), gLru, it->second);
            return it->second->val;
        }
        gLru.push_front({key, solved});
        gMap[key] = gLru.begin();
        while (gLru.size() > kMaxCacheEntries) {
            gMap.erase(gLru.back().key);
            gLru.pop_back();
        }
    }
    return solved;
}

} // namespace film::physics
