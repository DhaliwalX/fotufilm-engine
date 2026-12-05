#include "film/core/stats_and_solvers.hpp"
#include "film/assets/spectral.hpp"

#include <algorithm>
#include <cmath>

namespace film::core {

namespace {

constexpr double kLn10           = 2.30258509299404568402;
constexpr float  kLog10Of2       = 0.30102999566f;
constexpr float  kLogHPerLightPt = 0.025f; // Standard cinema Bell & Howell printer point = 0.025 log10(H)
constexpr float  kLogHPerCCUnit  = 0.003f; // Standard enlarger dichroic 100 CC = 0.30 log10(H) = 1.0 stop (matches optical_print.cpp!)

bool hasPopulatedDyes(const FilmMaterial& mat) noexcept {
    if (mat.layout == DensityLayout::MonoSilver) {
        for (float v : mat.unit_dyes[0]) if (v > 0.2f) return true;
        return false;
    }
    for (int c = 0; c < 3; ++c) {
        bool any = false;
        for (float v : mat.unit_dyes[c]) if (v > 0.2f) { any = true; break; }
        if (!any) return false;
    }
    return true;
}

// Compute exact 81-band broadband optical density delta: -(log10(E_c(d)) - log10(E_c(nominal_midgrey_d)))
// Captures real dye widths, signed orange-mask couplers, Callier Q, and spectral crosstalk across any film stock!
std::array<float, 3> broadbandOpticalDeltaD(const FilmMaterial& mat,
                                            const std::array<float, 3>& d_sample,
                                            const Spectrum81& lamp,
                                            const std::array<Spectrum81, 3>& sens,
                                            float callier_blend = 0.0f) noexcept
{
    const double cb = std::clamp(static_cast<double>(callier_blend), 0.0, 1.0);
    auto evalLogE = [&](const std::array<float, 3>& d) {
        std::array<double, 3> out{0.0, 0.0, 0.0};
        for (int c = 0; c < 3; ++c) {
            double e = 0.0;
            for (size_t w = 0; w < kSpectralBands; ++w) {
                double D = static_cast<double>(mat.base_mask_spectrum[w]);
                if (mat.layout == DensityLayout::MonoSilver) {
                    double q0 = 1.0 + cb * (static_cast<double>(mat.callier_q[0]) - 1.0);
                    D += q0 * static_cast<double>(d[0]) * static_cast<double>(mat.unit_dyes[0][w]);
                } else {
                    for (int k = 0; k < 3; ++k) {
                        double qk = 1.0 + cb * (static_cast<double>(mat.callier_q[k]) - 1.0);
                        D += qk * static_cast<double>(d[k]) * static_cast<double>(mat.unit_dyes[k][w]);
                    }
                }
                e += static_cast<double>(lamp[w]) * std::exp(-D * kLn10) * static_cast<double>(sens[c][w]);
            }
            out[c] = std::log10(std::max(e, 1e-12));
        }
        return out;
    };
    std::array<float, 3> dMg = {mat.nominal_midgrey_d[0], mat.nominal_midgrey_d[1], mat.nominal_midgrey_d[2]};
    auto leSample = evalLogE(d_sample);
    auto leMg     = evalLogE(dMg);
    return {
        static_cast<float>(-(leSample[0] - leMg[0])),
        static_cast<float>(-(leSample[1] - leMg[1])),
        static_cast<float>(-(leSample[2] - leMg[2]))
    };
}

void receiverForMedium(SolverMediumKind kind,
                       FilmPolarity polarity,
                       const SolverMediumProfile* target_medium,
                       Spectrum81& out_lamp,
                       std::array<Spectrum81, 3>& out_sens,
                       float& out_callier_blend) noexcept
{
    using namespace film::assets;
    if (target_medium && target_medium->has_receiver) {
        out_lamp          = target_medium->lamp;
        out_sens          = target_medium->sens;
        out_callier_blend = target_medium->callier_blend;
        return;
    }
    out_callier_blend = 0.0f;
    switch (kind) {
        case SolverMediumKind::DigitalOutput:
            out_lamp = illuminantD65Norm();
            out_sens = (polarity == FilmPolarity::Positive) ? isoStatusAWeights() : isoStatusMWeights();
            break;
        case SolverMediumKind::TransmissionPrint: {
            // Narrowband 3-beam cinema release printer + Vision-class receiver fallback
            auto rL = gaussianSpectrum(685.0f, 25.0f, 1.0f);
            auto gL = gaussianSpectrum(548.0f, 20.0f, 1.0f);
            auto bL = gaussianSpectrum(462.0f, 22.0f, 1.0f);
            for (size_t i = 0; i < kSpectralBands; ++i) out_lamp[i] = rL[i] + gL[i] + bL[i];
            out_sens = {
                gaussianSpectrum(695.0f, 32.0f, 1.0f),
                gaussianSpectrum(550.0f, 24.0f, 1.0f),
                gaussianSpectrum(465.0f, 26.0f, 1.0f)
            };
            break;
        }
        case SolverMediumKind::ReflectionPaper:
            out_lamp = planckianIlluminantNorm(3200.0f);
            out_sens = {
                gaussianSpectrum(695.0f, 36.0f, 1.0f),
                gaussianSpectrum(548.0f, 26.0f, 1.0f),
                gaussianSpectrum(472.0f, 28.0f, 1.0f)
            };
            break;
        case SolverMediumKind::DirectView:
            out_lamp = illuminantD65Norm();
            out_sens = {cieYBar(), cieYBar(), cieYBar()};
            break;
    }
}

FilmPolarity effectiveMediumPolarity(SolverMediumKind kind,
                                     FilmPolarity film_polarity,
                                     const SolverMediumProfile* profile) noexcept
{
    if (profile) return profile->medium_polarity;
    if (kind == SolverMediumKind::ReflectionPaper && film_polarity == FilmPolarity::Positive) {
        return FilmPolarity::Positive; // Direct-positive print paper (e.g. Ilfochrome) for reversal slides
    }
    return FilmPolarity::Negative;
}

float quantileFromHist(const std::array<uint32_t, 256>& bins, uint32_t count, float q,
                       float bin_min, float bin_span) noexcept
{
    if (count == 0) return 0.0f;
    double target = std::clamp(static_cast<double>(q), 0.0, 1.0) * static_cast<double>(count);
    uint64_t accum = 0;
    for (int b = 0; b < 256; ++b) {
        uint64_t prev = accum;
        accum += bins[b];
        if (static_cast<double>(accum) >= target) {
            double frac = (bins[b] > 0) ? ((target - static_cast<double>(prev)) / static_cast<double>(bins[b])) : 0.5;
            double pos = (static_cast<double>(b) + std::clamp(frac, 0.0, 1.0)) / 256.0;
            return static_cast<float>(bin_min + pos * bin_span);
        }
    }
    return bin_min + bin_span;
}

} // namespace

FilmStats finalizeFilmStatsFromHistogram(const std::array<std::array<uint32_t, 256>, 4>& hist,
                                         uint32_t valid_pixels,
                                         uint32_t total_pixels,
                                         float bin_min_d,
                                         float bin_max_d) noexcept
{
    FilmStats out{};
    out.valid_pixel_count = valid_pixels;
    out.total_pixel_count = total_pixels;
    out.histogram         = hist;

    const float span = std::max(bin_max_d - bin_min_d, 1e-4f);
    for (int c = 0; c < 4; ++c) {
        uint64_t cnt = 0;
        double sum = 0.0;
        double sumTrans = 0.0;
        for (int b = 0; b < 256; ++b) {
            uint32_t bc = hist[c][b];
            cnt += bc;
            if (bc > 0) {
                double center = bin_min_d + ((static_cast<double>(b) + 0.5) / 256.0) * span;
                sum += static_cast<double>(bc) * center;
                sumTrans += static_cast<double>(bc) * std::pow(10.0, -center);
            }
        }
        uint32_t n = static_cast<uint32_t>(cnt);
        out.mean_d[c] = (n > 0) ? static_cast<float>(sum / static_cast<double>(n)) : 0.0f;
        out.log_mean_d[c] = (n > 0 && sumTrans > 0.0)
            ? static_cast<float>(-std::log10(std::max(sumTrans / static_cast<double>(n), 1e-12)))
            : 0.0f;
        out.p01_d[c]  = quantileFromHist(hist[c], n, 0.01f, bin_min_d, span);
        out.p05_d[c]  = quantileFromHist(hist[c], n, 0.05f, bin_min_d, span);
        out.p25_d[c]  = quantileFromHist(hist[c], n, 0.25f, bin_min_d, span);
        out.p50_d[c]  = quantileFromHist(hist[c], n, 0.50f, bin_min_d, span);
        out.p75_d[c]  = quantileFromHist(hist[c], n, 0.75f, bin_min_d, span);
        out.p95_d[c]  = quantileFromHist(hist[c], n, 0.95f, bin_min_d, span);
        out.p99_d[c]  = quantileFromHist(hist[c], n, 0.99f, bin_min_d, span);
    }
    for (int c = 0; c < 3; ++c) {
        out.estimated_flare_rgb[c] = (valid_pixels > 0)
            ? static_cast<float>(std::pow(10.0, -std::clamp(static_cast<double>(out.p99_d[c]), 0.0, 5.0)))
            : 0.0f;
    }
    return out;
}

void OutputSolvers::solveAutoExposure(const FilmStats& proxy_stats,
                                      const FilmMaterial& material,
                                      ExposureReference exp_ref,
                                      bool force_meter,
                                      MediumSolverControls& in_out_controls,
                                      float nominal_gamma,
                                      const SolverMediumProfile* target_medium) noexcept
{
    // Strict §7.3 ExposureReference policy: calibrated FilmSimulator keeps nominal calibration unless force_meter!
    if (exp_ref == ExposureReference::KnownCalibrated && !force_meter) {
        switch (in_out_controls.kind) {
            case SolverMediumKind::ReflectionPaper:
                in_out_controls.paper_exposure_ev = 0.0f;
                break;
            case SolverMediumKind::TransmissionPrint:
                in_out_controls.print_exposure_ev = 0.0f;
                break;
            case SolverMediumKind::DigitalOutput:
                in_out_controls.digital_exposure_ev = 0.0f;
                break;
            case SolverMediumKind::DirectView:
                in_out_controls.direct_view_gain_ev = 0.0f;
                break;
        }
        return;
    }

    if (proxy_stats.valid_pixel_count == 0) return;

    // Measure broadband optical density shift through the target print/paper/densitometer receiver.
    // For optical printing (TransmissionPrint / ReflectionPaper), luminance-weighting (0.2126 R + 0.7152 G + 0.0722 B)
    // across the receiver's R/G/B channels prevents dye crosstalk from biasing final print L*!
    int ch = (material.layout == DensityLayout::MonoSilver) ? 0 : 1;
    float deltaD = proxy_stats.p50_d[ch] - material.nominal_midgrey_d[ch];
    if (hasPopulatedDyes(material)) {
        Spectrum81 lamp{};
        std::array<Spectrum81, 3> sens{};
        float callierBlend = 0.0f;
        receiverForMedium(in_out_controls.kind, material.polarity, target_medium, lamp, sens, callierBlend);
        std::array<float, 3> p50 = (material.layout == DensityLayout::MonoSilver)
            ? std::array<float, 3>{proxy_stats.p50_d[0], proxy_stats.p50_d[0], proxy_stats.p50_d[0]}
            : std::array<float, 3>{proxy_stats.p50_d[0], proxy_stats.p50_d[1], proxy_stats.p50_d[2]};
        auto od = broadbandOpticalDeltaD(material, p50, lamp, sens, callierBlend);
        if (in_out_controls.kind == SolverMediumKind::TransmissionPrint ||
            in_out_controls.kind == SolverMediumKind::ReflectionPaper) {
            deltaD = 0.2126f * od[0] + 0.7152f * od[1] + 0.0722f * od[2];
        } else {
            deltaD = od[1];
        }
    }

    // Optical printing (negative onto RA-4/2383 OR positive slide onto Ilfochrome):
    // denser film (+deltaD) ALWAYS transmits less light (10^-deltaD), so printing light must
    // INCREASE by +deltaD / log10(2) stops to restore mid-grey regardless of film polarity!
    // DigitalOutput inverts negative density (polSign=+1) and transmits positive density (polSign=-1),
    // dividing Status M/A optical deltaD by Status M/A nominal_midtone_gamma (exact shader inverse!).
    float polSign = (material.polarity == FilmPolarity::Negative) ? 1.0f : -1.0f;
    float defaultGamma = (material.nominal_midtone_gamma > 0.1f)
        ? material.nominal_midtone_gamma
        : ((material.polarity == FilmPolarity::Positive) ? 1.85f : 0.65f);
    float gamma = std::clamp((nominal_gamma > 0.0f) ? nominal_gamma : defaultGamma, 0.25f, 4.0f);

    switch (in_out_controls.kind) {
        case SolverMediumKind::ReflectionPaper:
            in_out_controls.paper_exposure_ev = std::clamp(deltaD / kLog10Of2, -6.0f, 6.0f);
            break;
        case SolverMediumKind::TransmissionPrint:
            in_out_controls.print_exposure_ev = std::clamp(deltaD / kLog10Of2, -6.0f, 6.0f);
            break;
        case SolverMediumKind::DigitalOutput:
            in_out_controls.digital_exposure_ev = std::clamp(-(polSign * deltaD) / (gamma * kLog10Of2), -6.0f, 6.0f);
            break;
        case SolverMediumKind::DirectView:
            in_out_controls.direct_view_gain_ev = std::clamp(deltaD / kLog10Of2, -6.0f, 6.0f);
            break;
    }
}

void OutputSolvers::solvePickNeutral(std::array<float, 3> sampled_net_density,
                                     const FilmMaterial& material,
                                     MediumSolverControls& in_out_controls,
                                     float nominal_gamma,
                                     const SolverMediumProfile* target_medium) noexcept
{
    if (material.layout == DensityLayout::MonoSilver) return;

    // Broadband optical density residuals anchored on Green (delta_G == 0) using the target medium's
    // exact 81-band spectral receiver & lamp (exact analytical inverse for optical prints & DigitalOutput!).
    float errR = (sampled_net_density[0] - material.nominal_midgrey_d[0])
               - (sampled_net_density[1] - material.nominal_midgrey_d[1]);
    float errB = (sampled_net_density[2] - material.nominal_midgrey_d[2])
               - (sampled_net_density[1] - material.nominal_midgrey_d[1]);
    if (hasPopulatedDyes(material)) {
        Spectrum81 lamp{};
        std::array<Spectrum81, 3> sens{};
        float callierBlend = 0.0f;
        receiverForMedium(in_out_controls.kind, material.polarity, target_medium, lamp, sens, callierBlend);
        auto od = broadbandOpticalDeltaD(material, sampled_net_density, lamp, sens, callierBlend);
        errR = od[0] - od[1];
        errB = od[2] - od[1];
    }

    float polSign = (material.polarity == FilmPolarity::Negative) ? 1.0f : -1.0f;
    float defaultGamma = (material.nominal_midtone_gamma > 0.1f)
        ? material.nominal_midtone_gamma
        : ((material.polarity == FilmPolarity::Positive) ? 1.85f : 0.65f);
    float gamma = std::clamp((nominal_gamma > 0.0f) ? nominal_gamma : defaultGamma, 0.25f, 4.0f);

    switch (in_out_controls.kind) {
        case SolverMediumKind::TransmissionPrint: {
            float gPt = in_out_controls.printer_lights_rgb[1];
            in_out_controls.printer_lights_rgb[0] = std::clamp(gPt + errR / kLogHPerLightPt, 0.0f, 50.0f);
            in_out_controls.printer_lights_rgb[2] = std::clamp(gPt + errB / kLogHPerLightPt, 0.0f, 50.0f);
            break;
        }
        case SolverMediumKind::ReflectionPaper: {
            float prevNetEv = in_out_controls.paper_exposure_ev
                            - (in_out_controls.dichroic_cmy[1] * kLogHPerCCUnit) / kLog10Of2;
            float dLH[3] = { errR, 0.0f, errB };
            float maxLH = std::max({dLH[0], dLH[1], dLH[2]});
            for (int c = 0; c < 3; ++c) {
                float filterLogH = maxLH - dLH[c];
                in_out_controls.dichroic_cmy[c] = std::clamp(filterLogH / kLogHPerCCUnit, 0.0f, 170.0f);
            }
            float newGreenFilterLogH = in_out_controls.dichroic_cmy[1] * kLogHPerCCUnit;
            in_out_controls.paper_exposure_ev = std::clamp(prevNetEv + newGreenFilterLogH / kLog10Of2, -6.0f, 6.0f);
            break;
        }
        case SolverMediumKind::DigitalOutput: {
            // Exact analytical inverse of FusedDigitalFrag (both od and gamma are in Status M/A units!)
            in_out_controls.digital_cmy_balance[0] = std::clamp(-(polSign * errR) / (gamma * kLog10Of2), -4.0f, 4.0f);
            in_out_controls.digital_cmy_balance[1] = 0.0f;
            in_out_controls.digital_cmy_balance[2] = std::clamp(-(polSign * errB) / (gamma * kLog10Of2), -4.0f, 4.0f);
            break;
        }
        case SolverMediumKind::DirectView:
            break;
    }
}

MediumSolverControls OutputSolvers::transferIntent(const MediumSolverControls& from_controls,
                                                   SolverMediumKind target_kind,
                                                   const FilmMaterial& material,
                                                   const SolverMediumProfile* from_medium,
                                                   const SolverMediumProfile* target_medium) noexcept
{
    MediumSolverControls dst{};
    dst.kind = target_kind;
    if (from_controls.kind == target_kind) return from_controls;

    // Extract canonical FINAL-IMAGE brightness shift (positive = brighter final picture!)
    // and green-anchored R/B final-image color shift in print-equivalent log10(H) units (positive R = redder final image!)
    float imageBrightEv = 0.0f;
    float imageRedLogH  = 0.0f, imageBlueLogH = 0.0f;
    const float refGamma = (material.nominal_midtone_gamma > 0.1f)
        ? material.nominal_midtone_gamma
        : ((material.polarity == FilmPolarity::Positive) ? 1.85f : 0.65f);

    // Medium polarity sign: +1 for negative-working print/paper (RA-4, 2383), -1 for positive-working (Ilfochrome)
    const float fromSign   = (effectiveMediumPolarity(from_controls.kind, material.polarity, from_medium)   == FilmPolarity::Positive) ? -1.0f : 1.0f;
    const float targetSign = (effectiveMediumPolarity(target_kind,        material.polarity, target_medium) == FilmPolarity::Positive) ? -1.0f : 1.0f;

    switch (from_controls.kind) {
        case SolverMediumKind::ReflectionPaper: {
            // Negative-working (fromSign=+1): +ev -> darker (-imageBrightEv); +cyan filter -> redder (+imageRedLogH).
            // Positive-working (fromSign=-1, Ilfochrome): +ev -> brighter (+imageBrightEv); +cyan filter -> more cyan (-imageRedLogH).
            float fG = from_controls.dichroic_cmy[1] * kLogHPerCCUnit;
            imageBrightEv = -fromSign * (from_controls.paper_exposure_ev - fG / kLog10Of2);
            imageRedLogH  = +fromSign * (from_controls.dichroic_cmy[0] - from_controls.dichroic_cmy[1]) * kLogHPerCCUnit;
            imageBlueLogH = +fromSign * (from_controls.dichroic_cmy[2] - from_controls.dichroic_cmy[1]) * kLogHPerCCUnit;
            break;
        }
        case SolverMediumKind::TransmissionPrint: {
            float gDelta = (from_controls.printer_lights_rgb[1] - 25.0f) * kLogHPerLightPt;
            imageBrightEv = -fromSign * (from_controls.print_exposure_ev + gDelta / kLog10Of2);
            imageRedLogH  = -fromSign * (from_controls.printer_lights_rgb[0] - from_controls.printer_lights_rgb[1]) * kLogHPerLightPt;
            imageBlueLogH = -fromSign * (from_controls.printer_lights_rgb[2] - from_controls.printer_lights_rgb[1]) * kLogHPerLightPt;
            break;
        }
        case SolverMediumKind::DigitalOutput: {
            // Positive digital_exposure_ev -> BRIGHTER image; positive cmy_balance[0] -> REDDER image!
            imageBrightEv = +from_controls.digital_exposure_ev * refGamma;
            imageRedLogH  = +(from_controls.digital_cmy_balance[0] - from_controls.digital_cmy_balance[1]) * refGamma * kLog10Of2;
            imageBlueLogH = +(from_controls.digital_cmy_balance[2] - from_controls.digital_cmy_balance[1]) * refGamma * kLog10Of2;
            break;
        }
        case SolverMediumKind::DirectView: {
            imageBrightEv = +from_controls.direct_view_gain_ev;
            break;
        }
    }

    // Map canonical final-image intent (imageBrightEv, imageRedLogH, imageBlueLogH) into target medium native controls
    switch (target_kind) {
        case SolverMediumKind::ReflectionPaper: {
            float printEv = -targetSign * imageBrightEv;
            float dLH[3]  = {-targetSign * imageRedLogH, 0.0f, -targetSign * imageBlueLogH};
            float maxLH = std::max({dLH[0], dLH[1], dLH[2]});
            for (int c = 0; c < 3; ++c) {
                dst.dichroic_cmy[c] = std::clamp((maxLH - dLH[c]) / kLogHPerCCUnit, 0.0f, 170.0f);
            }
            dst.paper_exposure_ev = std::clamp(printEv + (dst.dichroic_cmy[1] * kLogHPerCCUnit) / kLog10Of2, -6.0f, 6.0f);
            break;
        }
        case SolverMediumKind::TransmissionPrint: {
            dst.print_exposure_ev = std::clamp(-targetSign * imageBrightEv, -6.0f, 6.0f);
            dst.printer_lights_rgb = {
                std::clamp(25.0f - targetSign * imageRedLogH  / kLogHPerLightPt, 0.0f, 50.0f),
                25.0f,
                std::clamp(25.0f - targetSign * imageBlueLogH / kLogHPerLightPt, 0.0f, 50.0f)
            };
            break;
        }
        case SolverMediumKind::DigitalOutput: {
            dst.digital_exposure_ev = std::clamp(+imageBrightEv / refGamma, -6.0f, 6.0f);
            dst.digital_cmy_balance = {
                std::clamp(+imageRedLogH  / (refGamma * kLog10Of2), -4.0f, 4.0f),
                0.0f,
                std::clamp(+imageBlueLogH / (refGamma * kLog10Of2), -4.0f, 4.0f)
            };
            break;
        }
        case SolverMediumKind::DirectView: {
            dst.direct_view_gain_ev = std::clamp(+imageBrightEv, -6.0f, 6.0f);
            break;
        }
    }
    return dst;
}

} // namespace film::core
