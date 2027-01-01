#include "film/assets/pack_loader.hpp"
#include "film/assets/status_unmix.hpp"
#include "film/assets/stock_json_import.hpp"

#include <algorithm>
#include <cmath>
#include <fstream>
#include <optional>

namespace film::assets {

namespace {

uint64_t fnv1aHashBytes(const void* data, size_t len, uint64_t seed = 14695981039346656037ull) noexcept {
    const auto* p = static_cast<const uint8_t*>(data);
    uint64_t h = seed;
    for (size_t i = 0; i < len; ++i) {
        h ^= p[i];
        h *= 1099511628211ull;
    }
    return h;
}

template <typename VecPtr>
bool validateSortedUniqueKeys(const VecPtr* vec) noexcept {
    if (!vec) return true;
    std::string_view prev;
    bool hasPrev = false;
    for (const auto* item : *vec) {
        if (!item || !item->id()) return false;
        std::string_view cur = item->id()->string_view();
        if (cur.empty() || cur.find('\0') != std::string_view::npos) return false;
        if (hasPrev && !(prev < cur)) return false; // Rejects both unsorted and duplicate keys!
        prev = cur;
        hasPrev = true;
    }
    return true;
}

bool validateBoundedFloatVector(const flatbuffers::Vector<float>* vec, float min_v, float max_v) noexcept {
    if (!vec) return true;
    for (float v : *vec) {
        if (!std::isfinite(v) || v < min_v || v > max_v) return false;
    }
    return true;
}

bool validateCleanRefId(const flatbuffers::String* s, bool required) noexcept {
    if (!s) return !required;
    std::string_view sv = s->string_view();
    if (sv.find('\0') != std::string_view::npos) return false;
    return required ? !sv.empty() : true;
}

bool validateFloatVector(const flatbuffers::Vector<float>* vec) noexcept {
    if (!vec) return true;
    for (float v : *vec) {
        if (!std::isfinite(v)) return false;
    }
    return true;
}

bool validateSpectralCurve(const SpectralCurve* sc, bool require_nonnegative = false) noexcept {
    if (!sc) return false;
    switch (sc->source_type()) {
        case SpectralSource::PlanckianSpec: {
            const auto* p = sc->source_as_PlanckianSpec();
            return p && std::isfinite(p->kelvin()) && p->kelvin() >= 1000.0f && p->kelvin() <= 100000.0f;
        }
        case SpectralSource::GaussianSpec: {
            const auto* g = sc->source_as_GaussianSpec();
            if (!g) return false;
            if (!std::isfinite(g->center_nm()) || !std::isfinite(g->fwhm_nm()) || !std::isfinite(g->peak())) {
                return false;
            }
            if (!(g->fwhm_nm() > 0.0f) || g->peak() < -1e6f || g->peak() > 1e6f) return false;
            if (require_nonnegative && g->peak() < 0.0f) return false;
            return true;
        }
        case SpectralSource::SampledSpec: {
            const auto* s = sc->source_as_SampledSpec();
            if (!s || !s->values() || s->values()->size() == 0) return false;
            if (!std::isfinite(s->start_nm()) || !std::isfinite(s->step_nm()) || !(s->step_nm() > 0.0f)) {
                return false;
            }
            for (float v : *s->values()) {
                if (!std::isfinite(v) || v < -1e6f || v > 1e6f) return false;
                if (require_nonnegative && v < 0.0f) return false;
            }
            return true;
        }
        default:
            return false;
    }
}

bool validateBoundedSpectrum(const SpectralCurve* sc, float min_v, float max_v) noexcept {
    if (!validateSpectralCurve(sc, min_v >= 0.0f)) return false;
    Spectrum81 spec = evaluateSpectralCurve(sc);
    for (float v : spec) {
        if (!std::isfinite(v) || v < min_v || v > max_v) return false;
    }
    return true;
}

bool validateUnitPeakDye(const SpectralCurve* sc) noexcept {
    if (!validateSpectralCurve(sc, false)) return false;
    Spectrum81 spec = evaluateSpectralCurve(sc);
    float pk = -1e30f;
    for (float v : spec) {
        if (!std::isfinite(v) || v < -1.5f || v > 1.5f) return false;
        pk = std::max(pk, v);
    }
    return pk >= 0.99f && pk <= 1.01f;
}

bool validateCurvePoints(const flatbuffers::Vector<flatbuffers::Offset<CurvePoint>>* pts, bool require_monotonic) noexcept {
    if (!pts || pts->size() < 2) return false;
    float prevX = 0.0f;
    bool hasPrev = false;
    for (const auto* pt : *pts) {
        if (!pt || !std::isfinite(pt->log_h()) || !std::isfinite(pt->density())) return false;
        if (pt->log_h() < -20.0f || pt->log_h() > 20.0f || pt->density() < -1.0f || pt->density() > 12.0f) {
            return false;
        }
        if (require_monotonic && hasPrev && !(pt->log_h() >= prevX)) return false;
        prevX = pt->log_h();
        hasPrev = true;
    }
    return true;
}

bool validateCharacteristicCurve(const CharacteristicCurve* cc) noexcept {
    if (!cc) return false;
    if (!std::isfinite(cc->toe_slope()) || !std::isfinite(cc->shoulder_slope())) return false;
    return validateCurvePoints(cc->points(), true);
}

// `section` (optional) is left naming the table group whose check failed.
bool validatePackTables(const AssetPack* root, const char** section = nullptr) noexcept {
    const char* ignoredSection = nullptr;
    const char*& where = section ? *section : ignoredSection;
    where = "schema_version";
    if (!root || root->schema_version() != 1u) return false;

    where = "table keys";
    if (!validateSortedUniqueKeys(root->dye_sets()) ||
        !validateSortedUniqueKeys(root->base_supports()) ||
        !validateSortedUniqueKeys(root->optical_stacks()) ||
        !validateSortedUniqueKeys(root->sensitometries()) ||
        !validateSortedUniqueKeys(root->granularities()) ||
        !validateSortedUniqueKeys(root->film_stocks()) ||
        !validateSortedUniqueKeys(root->reflection_papers()) ||
        !validateSortedUniqueKeys(root->transmission_prints())) {
        return false;
    }

    where = "dye_sets";
    if (root->dye_sets()) {
        for (const auto* ds : *root->dye_sets()) {
            if (!ds || !ds->unit_dyes()) return false;
            size_t n = ds->unit_dyes()->size();
            if (n != 1 && n != 3) return false;
            for (size_t i = 0; i < n; ++i) {
                if (!validateUnitPeakDye(ds->unit_dyes()->Get(i))) return false;
            }
            if (ds->silver_spectrum() && !validateUnitPeakDye(ds->silver_spectrum())) return false;
            if (!validateFloatVector(ds->mask_headroom_d())) return false;
            if (ds->callier_q()) {
                for (float q : *ds->callier_q()) {
                    if (!std::isfinite(q) || q < 1.0f) return false;
                }
            }
        }
    }

    where = "base_supports";
    if (root->base_supports()) {
        for (const auto* bs : *root->base_supports()) {
            if (!bs || !validateBoundedSpectrum(bs->base_mask_spectrum(), -0.5f, 6.0f)) return false;
            if (!std::isfinite(bs->thickness_um()) || !std::isfinite(bs->refractive_index()) ||
                !std::isfinite(bs->haze_sigma_mm())) {
                return false;
            }
            if (bs->backing_absorber() && !validateBoundedSpectrum(bs->backing_absorber(), -0.5f, 6.0f)) return false;
        }
    }

    where = "optical_stacks";
    if (root->optical_stacks()) {
        for (const auto* os : *root->optical_stacks()) {
            if (!os) return false;
            if (!validateBoundedFloatVector(os->emulsion_depths_um(), 0.0f, 500.0f) ||
                !validateBoundedFloatVector(os->mtf_sigma_mm(), 0.0f, 5.0f) ||
                !validateBoundedFloatVector(os->mtf_secondary_sigma_mm(), 0.0f, 5.0f) ||
                !validateBoundedFloatVector(os->mtf_primary_share(), 0.0f, 1.0f) ||
                !validateBoundedFloatVector(os->turb_near_sigma_mm(), 0.0f, 5.0f) ||
                !validateBoundedFloatVector(os->turb_wide_sigma_mm(), 0.0f, 5.0f) ||
                !validateBoundedFloatVector(os->turb_near_share(), 0.0f, 1.0f) ||
                !validateBoundedFloatVector(os->turb_strength_rgb(), 0.0f, 0.5f) ||
                !validateBoundedFloatVector(os->halo_components_mm(), 0.0f, 50.0f) ||
                !validateBoundedFloatVector(os->halo_weights(), 0.0f, 10.0f) ||
                !validateBoundedFloatVector(os->halo_strength_rgb(), 0.0f, 10.0f) ||
                !validateBoundedFloatVector(os->halo_return_matrix_3x3(), 0.0f, 1.0f)) {
                return false;
            }
            if (os->halo_strength_rgb() && os->halo_strength_rgb()->size() != 0 &&
                os->halo_strength_rgb()->size() != 1 && os->halo_strength_rgb()->size() != 3) {
                return false;
            }
            if (os->halo_return_matrix_3x3() && os->halo_return_matrix_3x3()->size() != 0 &&
                os->halo_return_matrix_3x3()->size() != 9) {
                return false;
            }
            if (os->backing_kind() > 5u) return false;
            if (os->halo_stack_params() && os->halo_stack_params()->size() != 0) {
                if (os->halo_stack_params()->size() != 14u) return false;
                if (!validateBoundedFloatVector(os->halo_stack_params(), 0.0f, 500.0f)) return false;
            }
        }
    }

    where = "sensitometries";
    if (root->sensitometries()) {
        for (const auto* sn : *root->sensitometries()) {
            if (!sn) return false;
            if (!std::isfinite(sn->iso()) || !(sn->iso() > 0.0f && sn->iso() <= 1e7f) ||
                !std::isfinite(sn->reference_illuminant_kelvin()) ||
                !(sn->reference_illuminant_kelvin() >= 1000.0f && sn->reference_illuminant_kelvin() <= 100000.0f) ||
                !std::isfinite(sn->reciprocity_threshold_s()) || !std::isfinite(sn->reciprocity_exponent())) {
                return false;
            }
            if (!sn->spectral_sensitivities()) return false;
            size_t ns = sn->spectral_sensitivities()->size();
            if (ns != 1 && ns != 3) return false;
            for (size_t i = 0; i < ns; ++i) {
                if (!validateSpectralCurve(sn->spectral_sensitivities()->Get(i), true)) return false;
            }
            if (!sn->conditions() || sn->conditions()->size() == 0) return false;
            for (const auto* cond : *sn->conditions()) {
                if (!cond || !std::isfinite(cond->push_pull_stops()) ||
                    !std::isfinite(cond->adjacency_radius_mm()) ||
                    cond->adjacency_radius_mm() < 0.0f || cond->adjacency_radius_mm() > 5.0f ||
                    !std::isfinite(cond->adjacency_strength()) ||
                    cond->adjacency_strength() < 0.0f || cond->adjacency_strength() > 4.0f) {
                    return false;
                }
                if (cond->dir_matrix_3x3() && cond->dir_matrix_3x3()->size() != 0 &&
                    cond->dir_matrix_3x3()->size() != 9) {
                    return false;
                }
                if (!validateFloatVector(cond->dir_matrix_3x3())) return false;
                if (cond->dir_release_kappa() && cond->dir_release_kappa()->size() != 0) {
                    if (cond->dir_release_kappa()->size() != 3) return false;
                    for (float k : *cond->dir_release_kappa()) {
                        if (!std::isfinite(k) || !(k > 0.0f)) return false;
                    }
                }
                if (cond->dir_release_gamma() && cond->dir_release_gamma()->size() != 0) {
                    if (cond->dir_release_gamma()->size() != 3) return false;
                    for (float g : *cond->dir_release_gamma()) {
                        if (!std::isfinite(g) || !(g >= 0.1f && g <= 10.0f)) return false;
                    }
                }
                if (!std::isfinite(cond->grain_strength_override()) ||
                    !std::isfinite(cond->grain_size_mm_override()) ||
                    !std::isfinite(cond->grain_fog_density_override()) ||
                    !std::isfinite(cond->adjacency_strength_override())) {
                    return false;
                }
                if (cond->grain_layer_weights_override() &&
                    cond->grain_layer_weights_override()->size() != 0) {
                    if (cond->grain_layer_weights_override()->size() != 3) return false;
                    if (!validateFloatVector(cond->grain_layer_weights_override())) return false;
                }
                if (!cond->curves() || cond->curves()->size() == 0) return false;
                for (const auto* cc : *cond->curves()) {
                    if (!validateCharacteristicCurve(cc)) return false;
                }
                if (cond->donor_curves()) {
                    if (cond->donor_curves()->size() > 3u) return false;
                    for (const auto* dc : *cond->donor_curves()) {
                        if (!validateCharacteristicCurve(dc)) return false;
                    }
                }
            }
            if (sn->donor_layers()) {
                if (sn->donor_layers()->size() > 3u) return false;
                for (const auto* dl : *sn->donor_layers()) {
                    if (!dl || !validateSpectralCurve(dl->spectral_sensitivity(), true)) return false;
                    if (dl->inhibition() && dl->inhibition()->size() != 3u) return false;
                    if (!validateFloatVector(dl->inhibition())) return false;
                    if (!std::isfinite(dl->release_kappa()) || !(dl->release_kappa() > 0.0f)) return false;
                    if (!std::isfinite(dl->release_gamma()) || !(dl->release_gamma() >= 0.1f && dl->release_gamma() <= 10.0f)) return false;
                    if (!validateCharacteristicCurve(dl->curve())) return false;
                }
            }
        }
    }

    where = "granularities";
    if (root->granularities()) {
        for (const auto* gr : *root->granularities()) {
            if (!gr) return false;
            if (!std::isfinite(gr->rms_at_d1()) || gr->rms_at_d1() < 0.0f || gr->rms_at_d1() > 1.0f ||
                !std::isfinite(gr->clump_radius_mm()) || gr->clump_radius_mm() < 0.0f || gr->clump_radius_mm() > 1.0f ||
                !std::isfinite(gr->mottle_share()) || gr->mottle_share() < 0.0f || gr->mottle_share() > 1.0f ||
                !std::isfinite(gr->mottle_radius_ratio()) || gr->mottle_radius_ratio() < 0.0f || gr->mottle_radius_ratio() > 64.0f ||
                !std::isfinite(gr->luma_corr_share()) || gr->luma_corr_share() < 0.0f || gr->luma_corr_share() > 1.0f) {
                return false;
            }
            if (!validateFloatVector(gr->layer_weights())) return false;
            if (gr->density_law() > 3u) return false;
            if (!std::isfinite(gr->fog_density()) || gr->fog_density() < 0.0f || gr->fog_density() > 6.0f ||
                !std::isfinite(gr->reversal_exponent()) || gr->reversal_exponent() < 0.1f || gr->reversal_exponent() > 5.0f ||
                !std::isfinite(gr->reversal_shoulder()) || gr->reversal_shoulder() < 0.1f || gr->reversal_shoulder() > 20.0f ||
                !std::isfinite(gr->crystal_radius_span()) || gr->crystal_radius_span() < 1.0f || gr->crystal_radius_span() > 20.0f ||
                !std::isfinite(gr->crystal_coating_scale()) || gr->crystal_coating_scale() < 0.25f || gr->crystal_coating_scale() > 4.0f) {
                return false;
            }
            if (gr->density_profile() && gr->density_profile()->size() != 0 && gr->density_profile()->size() != 18) {
                return false;
            }
            if (!validateBoundedFloatVector(gr->density_profile(), 0.0f, 100.0f)) return false;
            if (gr->crystal_sublayer_shares() && gr->crystal_sublayer_shares()->size() != 0) {
                if (gr->crystal_sublayer_shares()->size() != 4) return false;
                if (!validateBoundedFloatVector(gr->crystal_sublayer_shares(), 0.0f, 1.0f)) return false;
            }
            if (gr->density_response_curve() && gr->density_response_curve()->size() > 0) {
                if (!validateCurvePoints(gr->density_response_curve(), true)) return false;
            }
        }
    }

    where = "film_stocks";
    if (root->film_stocks()) {
        for (const auto* fs : *root->film_stocks()) {
            if (!fs || !validateCleanRefId(fs->dye_set_id(), true) ||
                !validateCleanRefId(fs->base_support_id(), true) ||
                !validateCleanRefId(fs->optical_stack_id(), false) ||
                !validateCleanRefId(fs->sensitometry_id(), true) ||
                !validateCleanRefId(fs->granularity_id(), false) ||
                !std::isfinite(fs->default_gauge_mm_w()) || !(fs->default_gauge_mm_w() > 0.0f && fs->default_gauge_mm_w() <= 1000.0f) ||
                !std::isfinite(fs->default_gauge_mm_h()) || !(fs->default_gauge_mm_h() > 0.0f && fs->default_gauge_mm_h() <= 1000.0f)) {
                return false;
            }
        }
    }

    where = "reflection_papers";
    if (root->reflection_papers()) {
        for (const auto* rp : *root->reflection_papers()) {
            if (!rp || !validateCleanRefId(rp->dye_set_id(), true) ||
                !validateBoundedSpectrum(rp->substrate_reflectance(), 0.0f, 2.0f)) return false;
            if (!std::isfinite(rp->paper_mtf_sigma_mm()) || rp->paper_mtf_sigma_mm() < 0.0f || rp->paper_mtf_sigma_mm() > 5.0f) return false;
            if (!rp->emulsion_components() || rp->emulsion_components()->size() == 0) return false;
            for (const auto* comp : *rp->emulsion_components()) {
                if (!comp || !comp->spectral_sensitivities() || !comp->curves()) return false;
                size_t ns = comp->spectral_sensitivities()->size();
                if (ns != 1 && ns != 3) return false;
                for (size_t i = 0; i < ns; ++i) {
                    if (!validateSpectralCurve(comp->spectral_sensitivities()->Get(i), true)) return false;
                }
                for (const auto* cc : *comp->curves()) {
                    if (!validateCharacteristicCurve(cc)) return false;
                }
            }
        }
    }

    where = "transmission_prints";
    if (root->transmission_prints()) {
        for (const auto* tp : *root->transmission_prints()) {
            if (!tp || !validateCleanRefId(tp->dye_set_id(), true) ||
                !validateCleanRefId(tp->base_support_id(), true) ||
                !validateCleanRefId(tp->sensitometry_id(), true)) return false;
            if (tp->timing_offset_logh() && tp->timing_offset_logh()->size() != 0 &&
                tp->timing_offset_logh()->size() != 3) {
                return false;
            }
            if (!validateFloatVector(tp->timing_offset_logh())) return false;
            if (tp->nominal_lad_status_a() && tp->nominal_lad_status_a()->size() != 0 &&
                tp->nominal_lad_status_a()->size() != 3) {
                return false;
            }
            if (!validateFloatVector(tp->nominal_lad_status_a())) return false;
        }
    }

    where = nullptr;
    return true;
}

const DyeSet* findDyeSet(const AssetPack* pack, std::string_view id) noexcept {
    if (!pack || !pack->dye_sets()) return nullptr;
    return pack->dye_sets()->LookupByKey(std::string(id).c_str());
}
const BaseSupport* findBaseSupport(const AssetPack* pack, std::string_view id) noexcept {
    if (!pack || !pack->base_supports()) return nullptr;
    return pack->base_supports()->LookupByKey(std::string(id).c_str());
}
const OpticalStack* findOpticalStack(const AssetPack* pack, std::string_view id) noexcept {
    if (!pack || !pack->optical_stacks()) return nullptr;
    return pack->optical_stacks()->LookupByKey(std::string(id).c_str());
}
const Sensitometry* findSensitometry(const AssetPack* pack, std::string_view id) noexcept {
    if (!pack || !pack->sensitometries()) return nullptr;
    return pack->sensitometries()->LookupByKey(std::string(id).c_str());
}
const Granularity* findGranularity(const AssetPack* pack, std::string_view id) noexcept {
    if (!pack || !pack->granularities()) return nullptr;
    return pack->granularities()->LookupByKey(std::string(id).c_str());
}

SampledCurve1D extractRawCurve(const CharacteristicCurve* cc) {
    SampledCurve1D out;
    if (!cc || !cc->points()) return out;
    out.log_h.reserve(cc->points()->size());
    out.density.reserve(cc->points()->size());
    for (const auto* pt : *cc->points()) {
        if (!pt) continue;
        out.log_h.push_back(pt->log_h());
        out.density.push_back(pt->density());
    }
    return out;
}

// Convert 3 integral-basis curves (StatusM / StatusA) into canonical AnalyticalNet curves via BaseAwareDyeUnmixer!
// Rejects unreachable/corrupt curves if any knot's unmixing residual exceeds 1e-3 D.
bool unmixCurveTripleInPlace(std::array<SampledCurve1D, 3>& curves,
                             DensityBasis basis,
                             const std::array<Spectrum81, 3>& unit_dyes,
                             const Spectrum81& base_mask)
{
    if (basis == DensityBasis::AnalyticalNet) return true;
    if (basis == DensityBasis::VisualDiffuse) return false;
    IntegralBasis ib = (basis == DensityBasis::StatusA) ? IntegralBasis::StatusA
                                                        : IntegralBasis::StatusM;
    BaseAwareDyeUnmixer unmixer = BaseAwareDyeUnmixer::forBasis(unit_dyes, base_mask, ib);

    std::vector<float> refX;
    refX.reserve(curves[0].log_h.size() + curves[1].log_h.size() + curves[2].log_h.size());
    for (int c = 0; c < 3; ++c) {
        refX.insert(refX.end(), curves[c].log_h.begin(), curves[c].log_h.end());
    }
    if (refX.empty()) return false;
    std::sort(refX.begin(), refX.end());
    std::vector<float> uniqX;
    uniqX.reserve(refX.size());
    for (float x : refX) {
        if (uniqX.empty() || std::abs(x - uniqX.back()) > 1e-6f) uniqX.push_back(x);
    }

    std::array<SampledCurve1D, 3> out;
    for (int c = 0; c < 3; ++c) {
        out[c].log_h = uniqX;
        out[c].density.resize(uniqX.size(), 0.0f);
    }
    constexpr double kMaxUnmixResidualD = 1e-3;
    for (size_t i = 0; i < uniqX.size(); ++i) {
        float lh = uniqX[i];
        std::array<double, 3> targetNet = {
            curves[0].evaluate(lh),
            curves[1].evaluate(lh),
            curves[2].evaluate(lh)
        };
        auto res = unmixer.unmixNetDensity(targetNet, false);
        if (!std::isfinite(res.max_residual_d) || res.max_residual_d > kMaxUnmixResidualD) {
            return false;
        }
        for (int c = 0; c < 3; ++c) {
            if (!std::isfinite(res.analytical_net_d[c])) return false;
            out[c].density[i] = static_cast<float>(res.analytical_net_d[c]);
        }
    }
    curves = std::move(out);
    return true;
}

bool isValidMonotonicCurve(const SampledCurve1D& c) noexcept {
    if (c.log_h.size() < 2 || c.log_h.size() != c.density.size()) return false;
    for (size_t i = 0; i < c.log_h.size(); ++i) {
        if (!std::isfinite(c.log_h[i]) || !std::isfinite(c.density[i])) return false;
        if (i > 0 && !(c.log_h[i] >= c.log_h[i - 1])) return false;
    }
    return true;
}

std::shared_ptr<FilmMaterial> buildFilmMaterial(
    std::string_view id,
    const DyeSet* ds,
    const BaseSupport* bs,
    const std::array<SampledCurve1D, 3>& resolved_curves,
    bool is_mono,
    const std::optional<std::array<float, 3>>& nominal_midgrey_override = std::nullopt)
{
    auto mat = std::make_shared<FilmMaterial>();
    mat->id = std::string(id);
    mat->polarity = (ds && ds->polarity() == Polarity::Positive) ? FilmPolarity::Positive : FilmPolarity::Negative;
    bool hasSilver = (ds && ds->silver_spectrum() != nullptr);
    mat->layout = is_mono ? DensityLayout::MonoSilver
                          : (hasSilver ? DensityLayout::ColorCMY_Silver : DensityLayout::ColorCMY);

    if (bs && bs->base_mask_spectrum()) {
        mat->base_mask_spectrum = evaluateSpectralCurve(bs->base_mask_spectrum());
    }
    if (ds && ds->unit_dyes()) {
        size_t n = std::min<size_t>(ds->unit_dyes()->size(), 3);
        for (size_t c = 0; c < n; ++c) {
            // Already validated to unit peak [0.99, 1.01] without silent renormalization
            mat->unit_dyes[c] = evaluateSpectralCurve(ds->unit_dyes()->Get(c));
        }
    }
    if (hasSilver) {
        mat->unit_dyes[3] = evaluateSpectralCurve(ds->silver_spectrum());
    }
    if (ds && ds->callier_q()) {
        for (size_t c = 0; c < std::min<size_t>(ds->callier_q()->size(), 4); ++c) {
            mat->callier_q[c] = ds->callier_q()->Get(c);
        }
    }
    for (int c = 0; c < 3; ++c) {
        mat->nominal_midgrey_d[c] = nominal_midgrey_override
            ? (*nominal_midgrey_override)[c]
            : resolved_curves[c].evaluate(0.0f);
        mat->nominal_dmax[c] = std::max(resolved_curves[c].dMax(), 1.0f);
    }
    mat->nominal_midgrey_d[3] = 0.0f;
    mat->nominal_dmax[3] = 3.5f;
    {
        // Compute canonical DigitalOutput densitometric midtone slope |d(log10 E_G)/d(log10 H)|
        // using D65 + Status A (positive) or Status M (negative) so OutputSolvers is the exact analytical inverse!
        const int gCh = is_mono ? 0 : 1;
        if (!resolved_curves[gCh].log_h.empty()) {
            const auto& d65 = illuminantD65Norm();
            const auto& recvG = (mat->polarity == FilmPolarity::Positive)
                ? isoStatusAWeights()[1]
                : isoStatusMWeights()[1];
            auto evalLogEG = [&](float lh) {
                std::array<double, 3> d{};
                for (int c = 0; c < 3; ++c) {
                    d[c] = resolved_curves[is_mono ? 0 : c].evaluate(lh);
                }
                double e = 0.0;
                for (size_t w = 0; w < kSpectralBands; ++w) {
                    double D = mat->base_mask_spectrum[w];
                    if (is_mono) {
                        D += d[0] * mat->unit_dyes[0][w];
                    } else {
                        D += d[0] * mat->unit_dyes[0][w]
                           + d[1] * mat->unit_dyes[1][w]
                           + d[2] * mat->unit_dyes[2][w];
                    }
                    e += static_cast<double>(d65[w]) * std::exp(-D * 2.30258509299404568402) * static_cast<double>(recvG[w]);
                }
                return std::log10(std::max(e, 1e-12));
            };
            double lhP = evalLogEG( 0.30103f);
            double lhM = evalLogEG(-0.30103f);
            mat->nominal_midtone_gamma = static_cast<float>(std::clamp(std::abs(lhP - lhM) / (2.0 * 0.30103), 0.25, 4.0));
        } else {
            mat->nominal_midtone_gamma = (mat->polarity == FilmPolarity::Positive) ? 1.85f : 0.65f;
        }
    }

    uint64_t h = fnv1aHashBytes(mat->id.data(), mat->id.size());
    h = fnv1aHashBytes(&mat->polarity, sizeof(mat->polarity), h);
    h = fnv1aHashBytes(&mat->layout, sizeof(mat->layout), h);
    h = fnv1aHashBytes(mat->base_mask_spectrum.data(), sizeof(mat->base_mask_spectrum), h);
    h = fnv1aHashBytes(mat->unit_dyes.data(), sizeof(mat->unit_dyes), h);
    h = fnv1aHashBytes(mat->callier_q.data(), sizeof(mat->callier_q), h);
    h = fnv1aHashBytes(mat->nominal_midgrey_d.data(), sizeof(mat->nominal_midgrey_d), h);
    h = fnv1aHashBytes(mat->nominal_dmax.data(), sizeof(mat->nominal_dmax), h);
    mat->content_hash = h;
    return mat;
}

// Same rule the importer applies to a stock id: 1 to 160 bytes, no control characters.
bool isCleanStockId(std::string_view id) noexcept {
    if (id.empty() || id.size() > 160) return false;
    for (char ch : id) {
        const unsigned char c = static_cast<unsigned char>(ch);
        if (c < 0x20u || c == 0x7Fu) return false;
    }
    return true;
}

// Ids the engine gives its built-in generic materials; a run-time stock may not claim them.
bool isReservedStockId(std::string_view id) noexcept {
    return id.rfind("generic-", 0) == 0 || id.rfind("generic_", 0) == 0;
}

const char* describeRejectedStockSection(const char* section) noexcept {
    if (!section) return "the pack failed value validation";
    const std::string_view s(section);
    if (s == "dye_sets")       return "the image dye spectra are out of range (each dye needs a positive peak, with every other value between -1.5 and 1.5 times that peak)";
    if (s == "base_supports")  return "the film base / minimum density is outside -0.5...6 D";
    if (s == "optical_stacks") return "emulsionDiffusionMM or halationStrength is out of range (0...5 mm, 0...10)";
    if (s == "sensitometries") return "the sensitivities, reference illuminant, coupler terms or characteristic curves are out of range (curve densities must stay within -1...12 D above base, the illuminant within 1000...100000 K, couplerInhibition must be 3 x 3)";
    if (s == "granularities")  return "the grain parameters are out of range";
    if (s == "film_stocks")    return "the stock recipe is incomplete";
    return "the pack failed value validation";
}

} // namespace

float SampledCurve1D::evaluate(float x) const noexcept {
    if (log_h.empty() || density.empty() || !std::isfinite(x)) return 0.0f;
    if (x <= log_h.front()) return density.front();
    if (x >= log_h.back()) return density.back();
    auto it = std::upper_bound(log_h.begin(), log_h.end(), x);
    size_t hi = static_cast<size_t>(std::distance(log_h.begin(), it));
    if (hi >= log_h.size()) return density.back();
    size_t lo = (hi > 0) ? (hi - 1) : 0;
    float span = std::max(log_h[hi] - log_h[lo], 1e-12f);
    float t = (x - log_h[lo]) / span;
    return density[lo] * (1.0f - t) + density[hi] * t;
}

float SampledCurve1D::dMax() const noexcept {
    float m = 0.0f;
    for (float v : density) {
        if (std::isfinite(v)) m = std::max(m, v);
    }
    return m;
}

Spectrum81 evaluateSpectralCurve(const SpectralCurve* curve) noexcept {
    Spectrum81 out{};
    if (!curve) return out;
    switch (curve->source_type()) {
        case SpectralSource::PlanckianSpec: {
            const auto* p = curve->source_as_PlanckianSpec();
            if (!p || !std::isfinite(p->kelvin()) || !(p->kelvin() > 0.0f)) return out;
            return planckianIlluminantNorm(p->kelvin());
        }
        case SpectralSource::GaussianSpec: {
            const auto* g = curve->source_as_GaussianSpec();
            if (!g || !std::isfinite(g->center_nm()) || !std::isfinite(g->fwhm_nm()) ||
                !std::isfinite(g->peak()) || !(g->fwhm_nm() > 0.0f)) {
                return out;
            }
            return gaussianSpectrum(g->center_nm(), g->fwhm_nm(), g->peak());
        }
        case SpectralSource::SampledSpec: {
            const auto* s = curve->source_as_SampledSpec();
            if (!s || !s->values()) return out;
            std::span<const float> vals(s->values()->data(), s->values()->size());
            return resampleSpectrum81(s->start_nm(), s->step_nm(), vals);
        }
        default:
            return out;
    }
}

std::optional<AssetPackView> AssetPackView::mountBuffer(std::span<const uint8_t> bytes,
                                                        std::string* out_reason) noexcept {
    auto reject = [&](const char* why) -> std::optional<AssetPackView> {
        if (out_reason) *out_reason = why;
        return std::nullopt;
    };
    if (bytes.size() < 8) return reject("the buffer is too small to be an AssetPack");
    if (!AssetPackBufferHasIdentifier(bytes.data())) return reject("the buffer is not an AssetPack (missing FFPK identifier)");
    flatbuffers::Verifier verifier(bytes.data(), bytes.size());
    if (!VerifyAssetPackBuffer(verifier)) return reject("the AssetPack buffer is structurally corrupt");
    AssetPackView view;
    view.root_ = GetAssetPack(bytes.data());
    const char* section = nullptr;
    if (!validatePackTables(view.root_, &section)) return reject(describeRejectedStockSection(section));

    // Eagerly verify every listed recipe resolves cleanly (cross-table IDs, curve bases, unmix residuals <= 1e-3 D)
    if (view.root_->film_stocks()) {
        for (const auto* s : *view.root_->film_stocks()) {
            if (!s || !s->id() || !view.resolveFilmStock(s->id()->string_view()).has_value()) {
                return reject("a film stock's characteristic curves could not be resolved against its dyes and base "
                              "(for a reversal stock, its curves call for densities the dye set cannot form)");
            }
        }
    }
    if (view.root_->reflection_papers()) {
        for (const auto* p : *view.root_->reflection_papers()) {
            if (!p || !p->id() || !view.resolveReflectionPaper(p->id()->string_view()).has_value()) {
                return reject("a reflection paper could not be resolved");
            }
        }
    }
    if (view.root_->transmission_prints()) {
        for (const auto* t : *view.root_->transmission_prints()) {
            if (!t || !t->id() || !view.resolveTransmissionPrint(t->id()->string_view()).has_value()) {
                return reject("a transmission print could not be resolved");
            }
        }
    }
    view.runtime_ = std::make_shared<RuntimeStockRegistry>();
    return view;
}

std::optional<AssetPackView> AssetPackView::loadFile(const std::string& path) {
    std::ifstream f(path, std::ios::binary | std::ios::ate);
    if (!f) return std::nullopt;
    auto sz = f.tellg();
    if (sz <= 0) return std::nullopt;
    auto buf = std::make_shared<std::vector<uint8_t>>(static_cast<size_t>(sz));
    f.seekg(0, std::ios::beg);
    if (!f.read(reinterpret_cast<char*>(buf->data()), sz)) return std::nullopt;
    auto view = mountBuffer(*buf);
    if (!view) return std::nullopt;
    view->owned_storage_ = std::move(buf);
    return view;
}

std::vector<std::string> AssetPackView::listFilmStockIds() const {
    std::vector<std::string> ids;
    if (!root_ || !root_->film_stocks()) return ids;
    for (const auto* s : *root_->film_stocks())
        if (s && s->id()) ids.push_back(s->id()->str());
    return ids;
}

std::vector<std::string> AssetPackView::listReflectionPaperIds() const {
    std::vector<std::string> ids;
    if (!root_ || !root_->reflection_papers()) return ids;
    for (const auto* p : *root_->reflection_papers())
        if (p && p->id()) ids.push_back(p->id()->str());
    return ids;
}

std::vector<std::string> AssetPackView::listTransmissionPrintIds() const {
    std::vector<std::string> ids;
    if (!root_ || !root_->transmission_prints()) return ids;
    for (const auto* t : *root_->transmission_prints())
        if (t && t->id()) ids.push_back(t->id()->str());
    return ids;
}

namespace {

const FilmStockRecipe* findFilmStockRecipe(const AssetPack* pack, std::string_view id) noexcept {
    if (!pack || !pack->film_stocks()) return nullptr;
    return pack->film_stocks()->LookupByKey(std::string(id).c_str());
}

// Resolves film stock `id` out of `root`, which is either the mounted pack or the single-stock
// pack of a run-time stock. `revision_salt` is 0 for a pack stock. For a run-time stock it is the
// registry revision, folded into the material's content hash: everything downstream that caches by
// that hash (spectral LUTs, developed film, grain atlases, print calibration) then keys on the
// definition itself, so superseding a stock under the same id can never be served stale results.
std::optional<ResolvedFilmStock> resolveFilmStockIn(const AssetPack* root,
                                                    std::string_view id,
                                                    float push_pull_stops,
                                                    uint64_t revision_salt) {
    if (!root || !root->film_stocks() || !std::isfinite(push_pull_stops)) return std::nullopt;
    const auto* recipe = findFilmStockRecipe(root, id);
    if (!recipe) return std::nullopt;

    const auto* ds = recipe->dye_set_id() ? findDyeSet(root, recipe->dye_set_id()->string_view()) : nullptr;
    const auto* bs = recipe->base_support_id() ? findBaseSupport(root, recipe->base_support_id()->string_view()) : nullptr;
    const auto* os = recipe->optical_stack_id() ? findOpticalStack(root, recipe->optical_stack_id()->string_view()) : nullptr;
    const auto* sn = recipe->sensitometry_id() ? findSensitometry(root, recipe->sensitometry_id()->string_view()) : nullptr;
    const auto* gr = recipe->granularity_id() ? findGranularity(root, recipe->granularity_id()->string_view()) : nullptr;
    if (!ds || !bs || !sn || !ds->unit_dyes() || !sn->spectral_sensitivities()) return std::nullopt;

    size_t nDyes = ds->unit_dyes()->size();
    size_t nSens = sn->spectral_sensitivities()->size();
    if ((nDyes != 1 && nDyes != 3) || (nSens != 1 && nSens != 3)) return std::nullopt;

    ResolvedFilmStock out;
    out.id = recipe->id()->str();
    out.display_name = recipe->display_name() ? recipe->display_name()->str() : out.id;
    out.runtime_revision = revision_salt;
    out.iso = sn->iso();
    out.reference_illuminant_kelvin = sn->reference_illuminant_kelvin();
    out.default_gauge_mm_w = recipe->default_gauge_mm_w();
    out.default_gauge_mm_h = recipe->default_gauge_mm_h();

    bool isMono = (nDyes == 1);
    if (nSens == 1) {
        if (!isMono) return std::nullopt; // Reject mono sensitometry pointing at 3-dye color DyeSet
        Spectrum81 m = evaluateSpectralCurve(sn->spectral_sensitivities()->Get(0));
        out.spectral_sensitivities = {m, m, m};
    } else if (nSens == 3) {
        if (isMono) return std::nullopt;
        for (int c = 0; c < 3; ++c)
            out.spectral_sensitivities[c] = evaluateSpectralCurve(sn->spectral_sensitivities()->Get(c));
    } else {
        return std::nullopt;
    }

    Spectrum81 baseSpec = bs->base_mask_spectrum() ? evaluateSpectralCurve(bs->base_mask_spectrum()) : Spectrum81{};
    std::array<Spectrum81, 3> unitDyes{};
    for (size_t c = 0; c < nDyes; ++c) {
        unitDyes[c] = evaluateSpectralCurve(ds->unit_dyes()->Get(c));
    }

    const bool isPositive = (ds->polarity() == Polarity::Positive);

    struct ExtractedCondition {
        float                         stops = 0.0f;
        std::array<SampledCurve1D, 3> curves{};
        std::array<float, 9>          dir_matrix{};
        std::array<float, 3>          dir_kappa{1.0f, 1.0f, 1.0f};
        std::array<float, 3>          dir_gamma{1.0f, 1.0f, 1.0f};
        float                         adjacency_radius_mm = 0.0f;
        float                         adjacency_strength = 0.0f;
        float                         grain_strength_override = -1.0f;
        float                         grain_size_mm_override = -1.0f;
        float                         grain_fog_density_override = -1.0f;
        bool                          has_grain_layer_weights = false;
        std::array<float, 3>          grain_layer_weights_override{1.0f, 1.0f, 1.0f};
    };

    auto extractAndUnmixCondition = [&](const DevelopmentCondition* cond) -> std::optional<ExtractedCondition> {
        if (!cond || !cond->curves()) return std::nullopt;
        ExtractedCondition ec{};
        ec.stops = cond->push_pull_stops();
        std::optional<DensityBasis> curveBasis;
        for (const auto* cc : *cond->curves()) {
            if (!cc) continue;
            if (!curveBasis) curveBasis = cc->basis();
            else if (*curveBasis != cc->basis()) return std::nullopt;
            SampledCurve1D sc = extractRawCurve(cc);
            if (!isValidMonotonicCurve(sc)) return std::nullopt;
            switch (cc->layer()) {
                case LayerKind::Red:   ec.curves[0] = std::move(sc); break;
                case LayerKind::Green: ec.curves[1] = std::move(sc); break;
                case LayerKind::Blue:  ec.curves[2] = std::move(sc); break;
                case LayerKind::Mono:
                    if (!isMono) return std::nullopt;
                    ec.curves = {sc, sc, sc};
                    break;
                default: break;
            }
        }
        if (!isValidMonotonicCurve(ec.curves[0]) ||
            !isValidMonotonicCurve(ec.curves[1]) ||
            !isValidMonotonicCurve(ec.curves[2])) {
            return std::nullopt;
        }
        if (cond->dir_matrix_3x3() && cond->dir_matrix_3x3()->size() == 9) {
            for (int k = 0; k < 9; ++k) ec.dir_matrix[k] = cond->dir_matrix_3x3()->Get(k);
        }
        if (cond->dir_release_kappa() && cond->dir_release_kappa()->size() == 3) {
            for (int k = 0; k < 3; ++k) ec.dir_kappa[k] = cond->dir_release_kappa()->Get(k);
        }
        if (cond->dir_release_gamma() && cond->dir_release_gamma()->size() == 3) {
            for (int k = 0; k < 3; ++k) {
                float gv = cond->dir_release_gamma()->Get(k);
                ec.dir_gamma[k] = (std::isfinite(gv) && gv >= 0.1f) ? gv : 1.0f;
            }
        }
        ec.adjacency_radius_mm = cond->adjacency_radius_mm();
        ec.adjacency_strength = (cond->adjacency_strength_override() >= 0.0f)
            ? std::clamp(cond->adjacency_strength_override(), 0.0f, 4.0f)
            : std::clamp(cond->adjacency_strength(), 0.0f, 4.0f);
        ec.grain_strength_override = cond->grain_strength_override();
        ec.grain_size_mm_override = cond->grain_size_mm_override();
        ec.grain_fog_density_override = cond->grain_fog_density_override();
        if (cond->grain_layer_weights_override() && cond->grain_layer_weights_override()->size() == 3) {
            ec.has_grain_layer_weights = true;
            for (int c = 0; c < 3; ++c) {
                ec.grain_layer_weights_override[c] = cond->grain_layer_weights_override()->Get(c);
            }
        }

        const DensityBasis resolvedBasis = curveBasis.value_or(DensityBasis::AnalyticalNet);
        if (!isMono && resolvedBasis != DensityBasis::AnalyticalNet) {
            if (!unmixCurveTripleInPlace(ec.curves, resolvedBasis, unitDyes, baseSpec)) {
                return std::nullopt;
            }
        } else if (isMono && resolvedBasis == DensityBasis::VisualDiffuse) {
            for (float& d : ec.curves[0].density) {
                if (d < -1e-3f) return std::nullopt;
                d = static_cast<float>(unmixMonoVisualDensity(unitDyes[0], baseSpec, std::max(0.0f, d)));
            }
            ec.curves[1] = ec.curves[0];
            ec.curves[2] = ec.curves[0];
        } else if (isMono && resolvedBasis != DensityBasis::AnalyticalNet) {
            return std::nullopt;
        }
        return ec;
    };

    // Sort all valid development conditions by push_pull_stops.
    std::vector<const DevelopmentCondition*> sortedConds;
    if (sn->conditions()) {
        for (const auto* cond : *sn->conditions()) {
            if (cond && cond->curves()) sortedConds.push_back(cond);
        }
    }
    if (sortedConds.empty()) return std::nullopt;
    std::sort(sortedConds.begin(), sortedConds.end(),
              [](const DevelopmentCondition* a, const DevelopmentCondition* b) {
                  return a->push_pull_stops() < b->push_pull_stops();
              });

    const float clampedStops = std::clamp(push_pull_stops, -3.0f, 4.0f);
    const DevelopmentCondition* exactCond = nullptr;
    for (const auto* cond : sortedConds) {
        if (std::abs(cond->push_pull_stops() - clampedStops) <= 1e-4f) {
            exactCond = cond;
            break;
        }
    }

    auto findReversalMidLogH = [](const SampledCurve1D& c) -> float {
        if (c.log_h.empty()) return 0.0f;
        const float target = 0.5f * (c.density.front() + c.density.back());
        float lo = c.log_h.front(), hi = c.log_h.back();
        for (int it = 0; it < 36; ++it) {
            const float m = 0.5f * (lo + hi);
            if (c.evaluate(m) > target) lo = m; else hi = m;
        }
        return 0.5f * (lo + hi);
    };

    const DevelopmentCondition* bestCond = sortedConds.front();
    float bestDiff = std::abs(bestCond->push_pull_stops() - clampedStops);
    for (const auto* cond : sortedConds) {
        const float diff = std::abs(cond->push_pull_stops() - clampedStops);
        if (diff < bestDiff) { bestDiff = diff; bestCond = cond; }
    }

    ExtractedCondition resolvedCond{};
    if (exactCond) {
        auto ec = extractAndUnmixCondition(exactCond);
        if (!ec) return std::nullopt;
        resolvedCond = std::move(*ec);
    } else if (sortedConds.size() >= 2 &&
               clampedStops > sortedConds.front()->push_pull_stops() &&
               clampedStops < sortedConds.back()->push_pull_stops()) {
        // Bracketed physical interpolation between adjacent stored conditions.
        const DevelopmentCondition* loCond = sortedConds.front();
        const DevelopmentCondition* hiCond = sortedConds.back();
        for (size_t i = 0; i + 1 < sortedConds.size(); ++i) {
            if (sortedConds[i]->push_pull_stops() <= clampedStops &&
                clampedStops <= sortedConds[i + 1]->push_pull_stops()) {
                loCond = sortedConds[i];
                hiCond = sortedConds[i + 1];
                break;
            }
        }
        auto ecLo = extractAndUnmixCondition(loCond);
        auto ecHi = extractAndUnmixCondition(hiCond);
        if (!ecLo || !ecHi) return std::nullopt;
        const float span = std::max(ecHi->stops - ecLo->stops, 1e-4f);
        const float t = std::clamp((clampedStops - ecLo->stops) / span, 0.0f, 1.0f);
        resolvedCond = *ecLo;
        resolvedCond.stops = clampedStops;

        const bool useShiftScaleRev = isPositive && (span > 0.25f);
        for (int c = 0; c < 3; ++c) {
            const auto& cLo = ecLo->curves[c];
            const auto& cHi = ecHi->curves[c];
            SampledCurve1D blended{};
            const float lhMin = std::min(cLo.log_h.front(), cHi.log_h.front());
            const float lhMax = std::max(cLo.log_h.back(),  cHi.log_h.back());
            constexpr int kN = 161;
            blended.log_h.resize(kN);
            blended.density.resize(kN);
            if (useShiftScaleRev) {
                const float midLo = findReversalMidLogH(cLo);
                const float midHi = findReversalMidLogH(cHi);
                const float midT  = (1.0f - t) * midLo + t * midHi;
                const float dMaxLo = std::max(cLo.density.front(), 1e-4f);
                const float dMaxHi = std::max(cHi.density.front(), 1e-4f);
                const float dMinLo = cLo.density.back();
                const float dMinHi = cHi.density.back();
                const float dMaxT  = (1.0f - t) * dMaxLo + t * dMaxHi;
                const float dMinT  = (1.0f - t) * dMinLo + t * dMinHi;
                for (int i = 0; i < kN; ++i) {
                    const float lh = lhMin + (lhMax - lhMin) * (static_cast<float>(i) / static_cast<float>(kN - 1));
                    const float uLo = std::clamp((cLo.evaluate(lh - midT + midLo) - dMinLo) / std::max(dMaxLo - dMinLo, 1e-4f), 0.0f, 1.0f);
                    const float uHi = std::clamp((cHi.evaluate(lh - midT + midHi) - dMinHi) / std::max(dMaxHi - dMinHi, 1e-4f), 0.0f, 1.0f);
                    blended.log_h[i] = lh;
                    blended.density[i] = std::max(0.0f, dMinT + ((1.0f - t) * uLo + t * uHi) * std::max(dMaxT - dMinT, 0.0f));
                }
            } else {
                for (int i = 0; i < kN; ++i) {
                    const float lh = lhMin + (lhMax - lhMin) * (static_cast<float>(i) / static_cast<float>(kN - 1));
                    blended.log_h[i] = lh;
                    blended.density[i] = std::max(0.0f, (1.0f - t) * cLo.evaluate(lh) + t * cHi.evaluate(lh));
                }
            }
            resolvedCond.curves[c] = std::move(blended);
        }
        for (int k = 0; k < 9; ++k) {
            resolvedCond.dir_matrix[k] = (1.0f - t) * ecLo->dir_matrix[k] + t * ecHi->dir_matrix[k];
        }
        for (int k = 0; k < 3; ++k) {
            resolvedCond.dir_kappa[k] = (1.0f - t) * ecLo->dir_kappa[k] + t * ecHi->dir_kappa[k];
            resolvedCond.dir_gamma[k] = (1.0f - t) * ecLo->dir_gamma[k] + t * ecHi->dir_gamma[k];
        }
        resolvedCond.adjacency_radius_mm = (1.0f - t) * ecLo->adjacency_radius_mm + t * ecHi->adjacency_radius_mm;
        resolvedCond.adjacency_strength = (1.0f - t) * ecLo->adjacency_strength + t * ecHi->adjacency_strength;
        if (ecLo->grain_strength_override >= 0.0f && ecHi->grain_strength_override >= 0.0f) {
            resolvedCond.grain_strength_override = (1.0f - t) * ecLo->grain_strength_override + t * ecHi->grain_strength_override;
        }
        if (ecLo->grain_size_mm_override >= 0.0f && ecHi->grain_size_mm_override >= 0.0f) {
            resolvedCond.grain_size_mm_override = (1.0f - t) * ecLo->grain_size_mm_override + t * ecHi->grain_size_mm_override;
        }
        if (ecLo->grain_fog_density_override >= 0.0f && ecHi->grain_fog_density_override >= 0.0f) {
            resolvedCond.grain_fog_density_override = (1.0f - t) * ecLo->grain_fog_density_override + t * ecHi->grain_fog_density_override;
        }
        if (ecLo->has_grain_layer_weights && ecHi->has_grain_layer_weights) {
            resolvedCond.has_grain_layer_weights = true;
            for (int c = 0; c < 3; ++c) {
                resolvedCond.grain_layer_weights_override[c] =
                    (1.0f - t) * ecLo->grain_layer_weights_override[c] + t * ecHi->grain_layer_weights_override[c];
            }
        }
    } else {
        // Physical sensitometric extrapolation/synthesis beyond stored condition endpoints
        // (e.g., pulling C-41/B&W/E-6 stocks that only list push conditions, or stocks without
        // authored conditions). Strictly preserves development monotonicity (dD/d(stops) >= 0 for
        // negatives; leftward first-developer shift & Dmax reduction for E-6 positive push).
        const DevelopmentCondition* anchorCond = (clampedStops < sortedConds.front()->push_pull_stops())
            ? sortedConds.front() : sortedConds.back();
        auto ecAnchor = extractAndUnmixCondition(anchorCond);
        if (!ecAnchor) return std::nullopt;
        const float ds = clampedStops - ecAnchor->stops;
        resolvedCond = *ecAnchor;
        resolvedCond.stops = clampedStops;

        if (std::abs(ds) > 1e-4f) {
            for (int c = 0; c < 3; ++c) {
                const auto& src = ecAnchor->curves[c];
                SampledCurve1D synth{};
                const float lhMin = src.log_h.front();
                const float lhMax = src.log_h.back();
                constexpr int kN = 161;
                synth.log_h.resize(kN);
                synth.density.resize(kN);

                if (isPositive) {
                    // E-6 reversal: first-developer shift (~1 stop per stop push/pull), Dmax drop on push,
                    // mild contrast steepening on push / softening on pull.
                    const float shiftLogH = 0.30103f * ds;
                    const float dMinA = src.density.back();
                    const float dMaxA = src.density.front();
                    const float spanA = std::max(dMaxA - dMinA, 1e-4f);
                    const float dMaxScale = (ds > 0.0f)
                        ? std::max(std::pow(0.88f, ds), 0.55f)
                        : std::min(1.0f + 0.03f * std::abs(ds), 3.95f / std::max(dMaxA, 1e-4f));
                    const float contrastExp = (ds > 0.0f)
                        ? (1.0f + 0.04f * ds)
                        : std::max(0.75f, 1.0f - 0.06f * std::abs(ds));
                    for (int i = 0; i < kN; ++i) {
                        const float lh = lhMin + (lhMax - lhMin) * (static_cast<float>(i) / static_cast<float>(kN - 1));
                        const float u = std::clamp((src.evaluate(lh + shiftLogH) - dMinA) / spanA, 0.0f, 1.0f);
                        const float shaped = (u > 0.0f) ? std::pow(u, contrastExp) : 0.0f;
                        synth.log_h[i] = lh;
                        synth.density[i] = std::max(0.0f, dMinA + shaped * spanA * dMaxScale);
                    }
                } else {
                    // Negative film (B&W or C-41/ECN-2): first-order monotonic development kinetics.
                    // Small true toe speed shift + smooth contrast scaling toward coated ceiling + push fog.
                    const float kGamma = (ds > 0.0f)
                        ? (1.0f + (isMono ? 0.20f : 0.16f) * ds)
                        : (1.0f / (1.0f + (isMono ? 0.18f : 0.14f) * std::abs(ds)));
                    const float speedShift = (isMono ? 0.055f : 0.040f) * ds;
                    const float dFloor = src.density.front();
                    const float dMaxA = src.density.back();
                    const float netMax = std::max(dMaxA - dFloor, 0.25f);
                    const float dCeil = std::max(netMax * 1.18f, netMax + 0.35f);
                    static constexpr float kColorFogCoeff[3] = {0.018f, 0.022f, 0.032f};
                    const float pushFog = (ds > 0.0f)
                        ? ((isMono ? 0.015f : kColorFogCoeff[c]) * std::pow(ds, 1.25f))
                        : 0.0f;
                    for (int i = 0; i < kN; ++i) {
                        const float lh = lhMin + (lhMax - lhMin) * (static_cast<float>(i) / static_cast<float>(kN - 1));
                        const float dNet = std::max(0.0f, src.evaluate(lh + speedShift) - dFloor);
                        const float frac = std::clamp(dNet / dCeil, 0.0f, 0.9999f);
                        const float dOut = dFloor + pushFog + dCeil * (1.0f - std::pow(1.0f - frac, kGamma));
                        synth.log_h[i] = lh;
                        synth.density[i] = std::max(0.0f, dOut);
                    }
                }
                resolvedCond.curves[c] = std::move(synth);
            }
            const float dirScale = std::clamp(1.0f + 0.06f * ds, 0.75f, 1.30f);
            for (int k = 0; k < 9; ++k) resolvedCond.dir_matrix[k] *= dirScale;
            resolvedCond.adjacency_radius_mm = std::clamp(
                resolvedCond.adjacency_radius_mm * std::clamp(std::pow(1.12f, ds), 0.70f, 1.60f),
                0.0f, 5.0f);
        }
    }
    out.hd_curves = std::move(resolvedCond.curves);
    out.dir_matrix_3x3 = resolvedCond.dir_matrix;
    out.dir_release_kappa = resolvedCond.dir_kappa;
    out.dir_release_gamma = resolvedCond.dir_gamma;
    out.adjacency_radius_mm = resolvedCond.adjacency_radius_mm;
    out.adjacency_strength  = std::clamp(resolvedCond.adjacency_strength, 0.0f, 4.0f);
    if (!isMono && sn->donor_layers()) {
        const size_t nDonors = std::min<size_t>(sn->donor_layers()->size(), 3u);
        out.donor_layers.reserve(nDonors);
        for (size_t di = 0; di < nDonors; ++di) {
            const auto* dl = sn->donor_layers()->Get(static_cast<flatbuffers::uoffset_t>(di));
            if (!dl) continue;
            ResolvedDonorLayer rdl;
            rdl.name = dl->name() ? dl->name()->str() : ("Donor" + std::to_string(di));
            rdl.spectral_sensitivity = evaluateSpectralCurve(dl->spectral_sensitivity());
            if (dl->inhibition() && dl->inhibition()->size() >= 3u) {
                for (int k = 0; k < 3; ++k) rdl.inhibition[k] = dl->inhibition()->Get(k);
            }
            rdl.release_kappa = std::max(dl->release_kappa(), 1e-4f);
            rdl.release_gamma = std::clamp(dl->release_gamma(), 0.1f, 10.0f);
            const CharacteristicCurve* donorCurveSrc = dl->curve();
            if (bestCond->donor_curves() && di < bestCond->donor_curves()->size() &&
                bestCond->donor_curves()->Get(static_cast<flatbuffers::uoffset_t>(di)) != nullptr) {
                donorCurveSrc = bestCond->donor_curves()->Get(static_cast<flatbuffers::uoffset_t>(di));
            }
            rdl.activation_curve = extractRawCurve(donorCurveSrc);
            if (!isValidMonotonicCurve(rdl.activation_curve)) return std::nullopt;
            out.donor_layers.push_back(std::move(rdl));
        }
    }

    if (!isValidMonotonicCurve(out.hd_curves[0]) ||
        !isValidMonotonicCurve(out.hd_curves[1]) ||
        !isValidMonotonicCurve(out.hd_curves[2])) {
        return std::nullopt;
    }

    // Anchor nominal_midgrey_d AND nominal_midtone_gamma to unpushed (0-stop) sensitometry
    // when pushed/pulled so fixed enlarger/printer/projector calibration represents the film's
    // nominal unpushed reference rather than silently re-timing & re-filtering D_pushed(logH=0).
    std::optional<ResolvedFilmStock> unpushedRef;
    std::optional<std::array<float, 3>> unpushedMidgreyOverride;
    if (std::abs(push_pull_stops) > 1e-4f) {
        unpushedRef = resolveFilmStockIn(root, id, 0.0f, revision_salt);
        if (unpushedRef && unpushedRef->material) {
            unpushedMidgreyOverride = std::array<float, 3>{
                unpushedRef->material->nominal_midgrey_d[0],
                unpushedRef->material->nominal_midgrey_d[1],
                unpushedRef->material->nominal_midgrey_d[2]
            };
        }
    }

    out.material = buildFilmMaterial(out.id, ds, bs, out.hd_curves, isMono, unpushedMidgreyOverride);
    if (revision_salt != 0 && out.material) {
        out.material->content_hash = fnv1aHashBytes(&revision_salt, sizeof(revision_salt), out.material->content_hash);
    }
    if (unpushedRef && unpushedRef->material && out.material) {
        out.material->nominal_midtone_gamma = unpushedRef->material->nominal_midtone_gamma;
    }

    if (bs) {
        out.base_thickness_um     = std::clamp(bs->thickness_um(), 20.0f, 1000.0f);
        out.base_refractive_index = std::clamp(bs->refractive_index(), 1.30f, 2.00f);
        out.base_haze_sigma_mm    = std::max(0.0f, bs->haze_sigma_mm());
        if (bs->backing_absorber()) {
            out.has_backing_absorber = true;
            out.backing_absorber_od  = evaluateSpectralCurve(bs->backing_absorber());
        }
    }

    if (os) {
        if (os->emulsion_depths_um() && os->emulsion_depths_um()->size() > 0) {
            if (os->emulsion_depths_um()->size() == 1) {
                const float d = std::max(0.0f, os->emulsion_depths_um()->Get(0));
                out.emulsion_depths_um = {d, d, d};
            } else {
                for (size_t c = 0; c < 3; ++c) {
                    out.emulsion_depths_um[c] = (c < os->emulsion_depths_um()->size())
                        ? std::max(0.0f, os->emulsion_depths_um()->Get(c)) : 0.0f;
                }
            }
        }
        if (os->mtf_sigma_mm()) {
            for (size_t c = 0; c < std::min<size_t>(os->mtf_sigma_mm()->size(), 3); ++c)
                out.mtf_sigma_mm[c] = os->mtf_sigma_mm()->Get(c);
        }
        if (os->mtf_secondary_sigma_mm()) {
            for (size_t c = 0; c < std::min<size_t>(os->mtf_secondary_sigma_mm()->size(), 3); ++c)
                out.mtf_secondary_sigma_mm[c] = os->mtf_secondary_sigma_mm()->Get(c);
        }
        if (os->mtf_primary_share()) {
            for (size_t c = 0; c < std::min<size_t>(os->mtf_primary_share()->size(), 3); ++c)
                out.mtf_primary_share[c] = std::clamp(os->mtf_primary_share()->Get(c), 0.0f, 1.0f);
        }
        auto loadOpticalTriple = [](const flatbuffers::Vector<float>* vec, std::array<float, 3>& dst, float lo, float hi) {
            if (!vec || vec->size() == 0) return;
            if (vec->size() == 1) {
                const float v = std::clamp(vec->Get(0), lo, hi);
                dst = {v, v, v};
            } else {
                for (size_t c = 0; c < 3; ++c) {
                    const float v = (c < vec->size()) ? vec->Get(c) : 0.0f;
                    dst[c] = std::clamp(v, lo, hi);
                }
            }
        };
        loadOpticalTriple(os->turb_near_sigma_mm(), out.turb_near_sigma_mm, 0.0f, 5.0f);
        loadOpticalTriple(os->turb_wide_sigma_mm(), out.turb_wide_sigma_mm, 0.0f, 5.0f);
        loadOpticalTriple(os->turb_near_share(),    out.turb_near_share,    0.0f, 1.0f);
        loadOpticalTriple(os->turb_strength_rgb(),  out.turb_strength_rgb,  0.0f, 0.5f);
        if (os->halo_components_mm()) {
            for (float v : *os->halo_components_mm()) out.halo_components_mm.push_back(v);
        }
        if (os->halo_weights()) {
            for (float v : *os->halo_weights()) out.halo_weights.push_back(v);
        }
        if (os->halo_strength_rgb() && os->halo_strength_rgb()->size() > 0) {
            out.has_halo_strength_rgb = true;
            if (os->halo_strength_rgb()->size() == 1) {
                float m = os->halo_strength_rgb()->Get(0);
                out.halo_strength_rgb = {m, m, m};
            } else {
                for (size_t c = 0; c < 3; ++c) {
                    out.halo_strength_rgb[c] = (c < os->halo_strength_rgb()->size())
                        ? os->halo_strength_rgb()->Get(c) : 0.0f;
                }
            }
        }
        if (os->halo_return_matrix_3x3() && os->halo_return_matrix_3x3()->size() == 9) {
            out.has_halo_return_matrix = true;
            for (size_t i = 0; i < 9; ++i) {
                out.halo_return_matrix_3x3[i] = std::clamp(os->halo_return_matrix_3x3()->Get(i), 0.0f, 1.0f);
            }
        }
        out.backing_kind = os->backing_kind();
        if (os->halo_stack_params() && os->halo_stack_params()->size() == 14u) {
            out.has_halo_stack_params = true;
            for (size_t i = 0; i < 14u; ++i) {
                out.halo_stack_params[i] = os->halo_stack_params()->Get(static_cast<flatbuffers::uoffset_t>(i));
            }
        }
    }
    if (gr) {
        out.grain_rms_48um        = gr->rms_at_d1();
        out.grain_clump_radius_mm = gr->clump_radius_mm();
        out.grain_mottle_share    = gr->mottle_share();
        out.grain_mottle_radius_ratio = (gr->mottle_radius_ratio() >= 2.0f) ? gr->mottle_radius_ratio() : 4.0f;
        out.grain_luma_corr_share = gr->luma_corr_share();
        if (gr->layer_weights() && gr->layer_weights()->size() >= 3) {
            for (int c = 0; c < 3; ++c) out.grain_layer_weights[c] = gr->layer_weights()->Get(c);
        }
        out.grain_density_law        = static_cast<GrainDensityLaw>(std::min<uint8_t>(gr->density_law(), 3u));
        out.grain_fog_density        = gr->fog_density();
        out.grain_reversal_exponent  = gr->reversal_exponent();
        out.grain_reversal_shoulder  = gr->reversal_shoulder();
        out.crystal_radius_span      = gr->crystal_radius_span();
        out.crystal_coating_scale    = gr->crystal_coating_scale();
        out.granularity_read_basis   = gr->read_basis();
        if (gr->density_profile() && gr->density_profile()->size() == 18) {
            for (int c = 0; c < 3; ++c)
                for (int j = 0; j < 6; ++j)
                    out.grain_density_profile[c][j] = gr->density_profile()->Get(static_cast<flatbuffers::uoffset_t>(c * 6 + j));
        }
        if (gr->crystal_sublayer_shares() && gr->crystal_sublayer_shares()->size() == 4) {
            float sum = 0.0f;
            for (int b = 0; b < 4; ++b) sum += gr->crystal_sublayer_shares()->Get(b);
            if (sum > 1e-5f) {
                for (int b = 0; b < 4; ++b) out.crystal_sublayer_shares[b] = gr->crystal_sublayer_shares()->Get(b) / sum;
            }
        }
    }
    // Apply optional per-condition physical grain overrides when authored in the condition.
    if (resolvedCond.grain_strength_override >= 0.0f) {
        out.grain_rms_48um = resolvedCond.grain_strength_override;
    }
    if (resolvedCond.grain_size_mm_override >= 0.0f) {
        out.grain_clump_radius_mm = resolvedCond.grain_size_mm_override;
    }
    if (resolvedCond.grain_fog_density_override >= 0.0f) {
        out.grain_fog_density = resolvedCond.grain_fog_density_override;
    }
    if (resolvedCond.has_grain_layer_weights) {
        out.grain_layer_weights = resolvedCond.grain_layer_weights_override;
    }

    // Compute exact per-channel analytical net density at the datasheet's diffuse visual density 1.0 anchor
    // (1.0 above D_min for Net, 1.0 gross for Gross). For color positive stocks whose curves are stored as
    // unmixed analytical dye concentrations (c_C, c_M, c_Y), mapping the visual 1.0 patch along the neutral
    // wedge anchors all 3 channels consistently without dye-cross-absorption bias.
    const bool useGross = (out.granularity_read_basis == GranularityReadBasis::Gross)
        || (out.granularity_read_basis == GranularityReadBasis::Auto
            && out.material && out.material->polarity == core::FilmPolarity::Positive);
    if (!isMono && out.material && out.material->polarity == core::FilmPolarity::Positive &&
        !out.hd_curves[0].log_h.empty() && !out.hd_curves[1].log_h.empty() && !out.hd_curves[2].log_h.empty()) {
        const auto& yBar = cieYBar();
        const auto d50 = illuminantDaylightNorm(5003.0f);
        constexpr double kLn10 = 2.30258509299404568402;
        double denom = 0.0, baseT = 0.0;
        for (size_t w = 0; w < core::kSpectralBands; ++w) {
            const double wt = static_cast<double>(yBar[w]) * static_cast<double>(d50[w]);
            denom += wt;
            baseT += wt * std::exp(-static_cast<double>(out.material->base_mask_spectrum[w]) * kLn10);
        }
        const double baseVisD = (denom > 1e-12 && baseT > 1e-12) ? -std::log10(baseT / denom) : 0.0;
        const double targetNetVisD = useGross ? std::clamp(1.0 - baseVisD, 0.05, 1.0) : 1.0;
        out.granularity_target_vis_d = static_cast<float>(targetNetVisD);

        auto evalNeutralNetVisD = [&](float lh) noexcept -> double {
            const double c0 = std::max(0.0, static_cast<double>(out.hd_curves[0].evaluate(lh)));
            const double c1 = std::max(0.0, static_cast<double>(out.hd_curves[1].evaluate(lh)));
            const double c2 = std::max(0.0, static_cast<double>(out.hd_curves[2].evaluate(lh)));
            double trans = 0.0;
            for (size_t w = 0; w < core::kSpectralBands; ++w) {
                const double wt = static_cast<double>(yBar[w]) * static_cast<double>(d50[w]);
                const double d = static_cast<double>(out.material->base_mask_spectrum[w])
                               + c0 * static_cast<double>(out.material->unit_dyes[0][w])
                               + c1 * static_cast<double>(out.material->unit_dyes[1][w])
                               + c2 * static_cast<double>(out.material->unit_dyes[2][w]);
                trans += wt * std::exp(-d * kLn10);
            }
            const double grossD = (denom > 1e-12 && trans > 1e-12) ? -std::log10(trans / denom) : 6.0;
            return std::max(grossD - baseVisD, 0.0);
        };

        float lo = out.hd_curves[1].log_h.front();
        float hi = out.hd_curves[1].log_h.back();
        for (int it = 0; it < 48; ++it) {
            const float mid = 0.5f * (lo + hi);
            if (evalNeutralNetVisD(mid) > targetNetVisD) lo = mid; else hi = mid;
        }
        const float lhAnchor = 0.5f * (lo + hi);
        for (int c = 0; c < 3; ++c) {
            out.granularity_anchor_net_d[c] = std::clamp(out.hd_curves[c].evaluate(lhAnchor), 0.05f, 3.0f);
        }
    } else if (useGross && out.material) {
        const float baseD = out.material->base_mask_spectrum[34];
        const float netA  = std::clamp(1.0f - baseD, 0.05f, 1.0f);
        out.granularity_anchor_net_d = {netA, netA, netA};
        out.granularity_target_vis_d = netA;
    } else {
        out.granularity_anchor_net_d = {1.0f, 1.0f, 1.0f};
        out.granularity_target_vis_d = 1.0f;
    }
    return out;
}

} // namespace

std::optional<ResolvedFilmStock> AssetPackView::resolveFilmStock(std::string_view id,
                                                                   float push_pull_stops) const {
    if (!std::isfinite(push_pull_stops)) return std::nullopt;
    // The mounted pack always wins; the run-time registry only ever adds ids the pack lacks.
    if (findFilmStockRecipe(root_, id)) {
        return resolveFilmStockIn(root_, id, push_pull_stops, 0);
    }
    if (runtime_) {
        if (auto entry = runtime_->find(id)) {
            return resolveFilmStockIn(entry->root, id, push_pull_stops, entry->revision);
        }
    }
    return std::nullopt;
}

// ---- Run-time film stocks ------------------------------------------------------------------------

std::shared_ptr<const RuntimeStockRegistry::Entry> RuntimeStockRegistry::find(std::string_view id) const {
    std::lock_guard<std::mutex> lk(mtx_);
    auto it = entries_.find(std::string(id));
    return (it == entries_.end()) ? nullptr : it->second;
}

std::vector<std::string> RuntimeStockRegistry::ids() const {
    std::vector<std::string> out;
    {
        std::lock_guard<std::mutex> lk(mtx_);
        out.reserve(entries_.size());
        for (const auto& kv : entries_) out.push_back(kv.first);
    }
    std::sort(out.begin(), out.end());
    return out;
}

void AssetPackView::attachRuntimeStocks(std::shared_ptr<RuntimeStockRegistry> registry) noexcept {
    if (registry) runtime_ = std::move(registry);
}

uint64_t AssetPackView::runtimeStockGeneration() const noexcept {
    return runtime_ ? runtime_->generation() : 0;
}

uint64_t AssetPackView::filmStockRevision(std::string_view id) const {
    if (!runtime_ || findFilmStockRecipe(root_, id)) return 0;
    auto entry = runtime_->find(id);
    return entry ? entry->revision : 0;
}

bool AssetPackView::isRuntimeFilmStock(std::string_view id) const {
    return filmStockRevision(id) != 0;
}

std::vector<std::string> AssetPackView::listRuntimeFilmStockIds() const {
    return runtime_ ? runtime_->ids() : std::vector<std::string>{};
}

RuntimeStockAddResult AssetPackView::addFilmStockJson(std::string_view json_utf8,
                                                      std::string_view id_override,
                                                      bool replace_existing) const {
    RuntimeStockAddResult result;
    if (!runtime_) {
        result.error = "this pack view has no run-time stock registry";
        return result;
    }
    // A malformed requested id is the caller's argument, not the document's fault.
    if (!id_override.empty() && !isCleanStockId(id_override)) {
        result.error = "the stock id must be 1 to 160 bytes with no control characters";
        result.id_conflict = true;
        return result;
    }
    StockJsonImportResult imported = importFilmStockJson(json_utf8, id_override);
    result.warnings = std::move(imported.warnings);
    result.ignored_fields = std::move(imported.ignored_fields);
    if (!imported.ok) {
        result.error = std::move(imported.error);
        return result;
    }
    result.stock_id = imported.stock_id;
    const std::string label = "stock '" + imported.stock_id + "': ";
    if (isReservedStockId(imported.stock_id)) {
        result.error = label + "ids beginning with 'generic' are reserved for the engine's built-in materials";
        result.id_conflict = true;
        return result;
    }
    if (findFilmStockRecipe(root_, imported.stock_id)) {
        result.error = label + "the mounted pack already defines a stock with this id; a run-time stock cannot replace it";
        result.id_conflict = true;
        return result;
    }

    // The single-stock pack goes through exactly the checks a mounted pack does, including a trial
    // resolve, before anything can render with it.
    auto entry = std::make_shared<RuntimeStockRegistry::Entry>();
    entry->id         = imported.stock_id;
    entry->pack_bytes = std::move(imported.pack_bytes);
    std::string reason;
    auto verified = mountBuffer(entry->pack_bytes, &reason);
    if (!verified) {
        result.error = label + reason;
        return result;
    }
    entry->root     = verified->root();
    entry->revision = fnv1aHashBytes(entry->pack_bytes.data(), entry->pack_bytes.size());
    if (entry->revision == 0) entry->revision = 1;

    std::lock_guard<std::mutex> lk(runtime_->mtx_);
    auto it = runtime_->entries_.find(entry->id);
    if (it != runtime_->entries_.end()) {
        if (!replace_existing) {
            result.error = label + "a run-time stock with this id is already registered";
            result.id_conflict = true;
            return result;
        }
        if (it->second->revision == entry->revision && it->second->pack_bytes == entry->pack_bytes) {
            result.ok = true;
            result.unchanged = true;
            return result;
        }
        it->second = std::move(entry);
        runtime_->generation_.fetch_add(1, std::memory_order_acq_rel);
        result.ok = true;
        result.replaced = true;
        return result;
    }
    runtime_->entries_.emplace(entry->id, entry);
    result.ok = true;
    return result;
}

bool AssetPackView::removeFilmStock(std::string_view id) const {
    if (!runtime_) return false;
    std::lock_guard<std::mutex> lk(runtime_->mtx_);
    auto it = runtime_->entries_.find(std::string(id));
    if (it == runtime_->entries_.end()) return false;
    runtime_->entries_.erase(it);
    runtime_->generation_.fetch_add(1, std::memory_order_acq_rel);
    return true;
}

float ResolvedFilmStock::granularityAnchorNetDensity(int channel) const noexcept {
    const int c = std::clamp(channel, 0, 2);
    return std::clamp(granularity_anchor_net_d[c], 0.05f, 3.0f);
}

float ResolvedFilmStock::evaluateGranularityModulation(int channel, float net_d) const noexcept {
    const int c = std::clamp(channel, 0, 2);
    const float fog = std::max(grain_fog_density, 0.0f);
    const float anchorNet = granularityAnchorNetDensity(c);
    const float anchor = std::max(anchorNet + fog, 1e-4f);
    const float here = std::max(net_d, 0.0f) + fog;

    auto evalDyeVar = [&](float d) noexcept -> float {
        const auto& p = grain_density_profile[c];
        const float amp  = p[0];
        const float toe  = std::max(p[1], 1e-4f);
        const float dec  = std::max(p[2], 1e-4f);
        const float hump = p[3];
        const float hd   = p[4];
        const float hw   = std::max(p[5], 1e-4f);
        const float off  = (d - hd) / hw;
        return (1.0f - std::exp(-d / toe))
             * (1.0f + amp * std::exp(-d / dec) + hump * std::exp(-0.5f * off * off));
    };
    auto evalSilverVar = [](float d) noexcept -> float {
        return d * std::pow(10.0f, 0.21004f * d + 0.06114f * d * d);
    };
    const float visScale = anchorNet / std::max(granularity_target_vis_d, 0.05f);
    const float revShoulder = std::max(grain_reversal_shoulder * visScale, 1e-4f);
    auto evalRevVar = [&](float d) noexcept -> float {
        const float pwr = std::pow(d / revShoulder, 2.0f * grain_reversal_exponent);
        return pwr / (1.0f + pwr);
    };

    float ratio = 1.0f;
    switch (grain_density_law) {
        case GrainDensityLaw::DyeCloud:
            ratio = evalDyeVar(here) / std::max(evalDyeVar(anchor), 1e-6f);
            break;
        case GrainDensityLaw::Silver:
            ratio = evalSilverVar(here) / std::max(evalSilverVar(anchor), 1e-6f);
            break;
        case GrainDensityLaw::Reversal:
            ratio = evalRevVar(here) / std::max(evalRevVar(anchor), 1e-20f);
            break;
        case GrainDensityLaw::Selwyn:
        default:
            ratio = here / anchor;
            break;
    }
    return std::sqrt(std::max(ratio, 0.0f));
}

std::optional<ResolvedReflectionPaper> AssetPackView::resolveReflectionPaper(std::string_view id) const {
    if (!root_ || !root_->reflection_papers()) return std::nullopt;
    const auto* recipe = root_->reflection_papers()->LookupByKey(std::string(id).c_str());
    if (!recipe) return std::nullopt;
    const auto* ds = recipe->dye_set_id() ? findDyeSet(root_, recipe->dye_set_id()->string_view()) : nullptr;
    if (!ds || !ds->unit_dyes()) return std::nullopt;
    size_t nDyes = ds->unit_dyes()->size();
    if (nDyes != 1 && nDyes != 3) return std::nullopt;

    ResolvedReflectionPaper out;
    out.id = recipe->id()->str();
    out.display_name = recipe->display_name() ? recipe->display_name()->str() : out.id;
    out.paper_mtf_sigma_mm = recipe->paper_mtf_sigma_mm();
    out.substrate_reflectance = evaluateSpectralCurve(recipe->substrate_reflectance());
    out.is_monochrome = (nDyes == 1);
    for (size_t c = 0; c < nDyes; ++c) {
        out.unit_dyes[c] = evaluateSpectralCurve(ds->unit_dyes()->Get(c));
    }
    Spectrum81 paperBaseDensity{};
    for (size_t w = 0; w < kSpectralBands; ++w) {
        paperBaseDensity[w] = -std::log10(std::max(out.substrate_reflectance[w], 1e-6f));
    }
    if (recipe->emulsion_components()) {
        for (const auto* comp : *recipe->emulsion_components()) {
            if (!comp || !comp->spectral_sensitivities() || !comp->curves()) return std::nullopt;
            size_t ns = comp->spectral_sensitivities()->size();
            if ((out.is_monochrome && ns != 1) || (!out.is_monochrome && ns != 3)) return std::nullopt;

            ResolvedPaperComponent rc;
            rc.name = comp->name() ? comp->name()->str() : "";
            for (const auto* sc : *comp->spectral_sensitivities())
                rc.spectral_sensitivities.push_back(evaluateSpectralCurve(sc));

            std::optional<DensityBasis> compBasis;
            if (!out.is_monochrome) {
                rc.curves.resize(3);
                for (const auto* cc : *comp->curves()) {
                    if (!cc) continue;
                    if (!compBasis) compBasis = cc->basis();
                    else if (*compBasis != cc->basis()) return std::nullopt;
                    SampledCurve1D sc = extractRawCurve(cc);
                    if (!isValidMonotonicCurve(sc)) return std::nullopt;
                    if (cc->layer() == LayerKind::Red) rc.curves[0] = std::move(sc);
                    else if (cc->layer() == LayerKind::Green) rc.curves[1] = std::move(sc);
                    else if (cc->layer() == LayerKind::Blue) rc.curves[2] = std::move(sc);
                    else return std::nullopt;
                }
                if (!isValidMonotonicCurve(rc.curves[0]) ||
                    !isValidMonotonicCurve(rc.curves[1]) ||
                    !isValidMonotonicCurve(rc.curves[2])) {
                    return std::nullopt;
                }
            } else {
                for (const auto* cc : *comp->curves()) {
                    if (!cc) continue;
                    if (!compBasis) compBasis = cc->basis();
                    else if (*compBasis != cc->basis()) return std::nullopt;
                    SampledCurve1D sc = extractRawCurve(cc);
                    if (!isValidMonotonicCurve(sc)) return std::nullopt;
                    rc.curves.push_back(std::move(sc));
                }
                if (rc.curves.empty()) return std::nullopt;
            }
            DensityBasis basis = compBasis.value_or(DensityBasis::AnalyticalNet);
            if (!out.is_monochrome && rc.curves.size() == 3 && basis == DensityBasis::StatusA) {
                // The sheet's three curves are one neutral wedge read through Status A filters, each filter
                // seeing all three overlapping dyes. Unmix the wedge once into the amount of dye each layer
                // forms at each exposure. Unmixing every colour's readings instead would cancel the overlap
                // the real paper has, and print strong colours stronger than it can.
                std::array<SampledCurve1D, 3> triple = {rc.curves[0], rc.curves[1], rc.curves[2]};
                if (!unmixCurveTripleInPlace(triple, basis, out.unit_dyes, Spectrum81{})) return std::nullopt;
                rc.curves = {std::move(triple[0]), std::move(triple[1]), std::move(triple[2])};
                out.curves_exclude_base = true;
            } else if (!out.is_monochrome && rc.curves.size() == 3 && basis != DensityBasis::AnalyticalNet) {
                std::array<SampledCurve1D, 3> triple = {rc.curves[0], rc.curves[1], rc.curves[2]};
                if (!unmixCurveTripleInPlace(triple, basis, out.unit_dyes, paperBaseDensity)) return std::nullopt;
                rc.curves = {std::move(triple[0]), std::move(triple[1]), std::move(triple[2])};
            } else if (out.is_monochrome && basis == DensityBasis::VisualDiffuse) {
                for (auto& c : rc.curves) {
                    for (float& d : c.density) {
                        if (d < -1e-3f) return std::nullopt;
                        d = static_cast<float>(unmixMonoVisualDensity(out.unit_dyes[0], paperBaseDensity, std::max(0.0f, d)));
                    }
                }
            } else if (basis != DensityBasis::AnalyticalNet) {
                return std::nullopt;
            }
            out.components.push_back(std::move(rc));
        }
    }
    if (out.components.empty()) return std::nullopt;
    return out;
}

std::optional<ResolvedTransmissionPrint> AssetPackView::resolveTransmissionPrint(std::string_view id) const {
    if (!root_ || !root_->transmission_prints()) return std::nullopt;
    const auto* recipe = root_->transmission_prints()->LookupByKey(std::string(id).c_str());
    if (!recipe) return std::nullopt;
    const auto* ds = recipe->dye_set_id() ? findDyeSet(root_, recipe->dye_set_id()->string_view()) : nullptr;
    const auto* bs = recipe->base_support_id() ? findBaseSupport(root_, recipe->base_support_id()->string_view()) : nullptr;
    const auto* sn = recipe->sensitometry_id() ? findSensitometry(root_, recipe->sensitometry_id()->string_view()) : nullptr;
    if (!ds || !bs || !sn || !ds->unit_dyes() || ds->unit_dyes()->size() != 3 ||
        !sn->spectral_sensitivities() || sn->spectral_sensitivities()->size() != 3 ||
        !sn->conditions() || sn->conditions()->size() == 0) {
        return std::nullopt;
    }

    ResolvedTransmissionPrint out;
    out.id = recipe->id()->str();
    out.display_name = recipe->display_name() ? recipe->display_name()->str() : out.id;
    out.is_intermediate = recipe->is_intermediate();

    for (int c = 0; c < 3; ++c) {
        out.spectral_sensitivities[c] = evaluateSpectralCurve(sn->spectral_sensitivities()->Get(c));
    }
    Spectrum81 baseSpec = bs->base_mask_spectrum() ? evaluateSpectralCurve(bs->base_mask_spectrum()) : Spectrum81{};
    std::array<Spectrum81, 3> unitDyes{};
    for (int c = 0; c < 3; ++c) {
        unitDyes[c] = evaluateSpectralCurve(ds->unit_dyes()->Get(c));
    }

    const auto* cond = sn->conditions()->Get(0);
    std::optional<DensityBasis> basis;
    if (cond && cond->curves()) {
        for (const auto* cc : *cond->curves()) {
            if (!cc) continue;
            if (!basis) basis = cc->basis();
            else if (*basis != cc->basis()) return std::nullopt;
            SampledCurve1D sc = extractRawCurve(cc);
            if (!isValidMonotonicCurve(sc)) return std::nullopt;
            if (cc->layer() == LayerKind::Red) out.hd_curves[0] = std::move(sc);
            else if (cc->layer() == LayerKind::Green) out.hd_curves[1] = std::move(sc);
            else if (cc->layer() == LayerKind::Blue) out.hd_curves[2] = std::move(sc);
        }
    }
    if (!isValidMonotonicCurve(out.hd_curves[0]) ||
        !isValidMonotonicCurve(out.hd_curves[1]) ||
        !isValidMonotonicCurve(out.hd_curves[2])) {
        return std::nullopt;
    }
    DensityBasis resolvedBasis = basis.value_or(DensityBasis::AnalyticalNet);
    // Kodak's sheets for 2383 and 2393 draw the dyes at the amounts that form a neutral, so their curves, one
    // neutral wedge read through Status A filters, unmix once into the dye each layer forms, as a paper's do.
    // The dyes then overlap in strong colours as they do on the film.
    const bool wedgeInDyeAmounts = out.id == "vision2383" || out.id == "vision2393";
    if (!out.is_intermediate && resolvedBasis == DensityBasis::StatusA && wedgeInDyeAmounts) {
        if (!unmixCurveTripleInPlace(out.hd_curves, resolvedBasis, unitDyes, Spectrum81{})) return std::nullopt;
        out.curves_exclude_base = true;
    } else if (!out.is_intermediate && resolvedBasis == DensityBasis::StatusA) {
        // The other print films keep their net Status A curves; PrintToXYZLUT unmixes every colour's readings.
        out.curves_are_status_a = true;
    } else if (resolvedBasis != DensityBasis::AnalyticalNet) {
        if (!unmixCurveTripleInPlace(out.hd_curves, resolvedBasis, unitDyes, baseSpec)) {
            return std::nullopt;
        }
    }

    if (recipe->timing_offset_logh() && recipe->timing_offset_logh()->size() == 3) {
        for (int c = 0; c < 3; ++c) out.timing_offset_logh[c] = recipe->timing_offset_logh()->Get(c);
    }

    std::optional<std::array<float, 3>> ladOverride;
    if (recipe->nominal_lad_status_a() && recipe->nominal_lad_status_a()->size() == 3) {
        out.has_lad_aim = true;
        std::array<double, 3> ladGross{};
        for (int c = 0; c < 3; ++c) {
            out.nominal_lad_status_a[c] = recipe->nominal_lad_status_a()->Get(c);
            ladGross[c] = static_cast<double>(out.nominal_lad_status_a[c]);
        }
        if (out.curves_are_status_a || out.curves_exclude_base) {
            // The LAD aim is read at logH = 0, where ffpack centers the release curves.
            ladOverride = std::array<float, 3>{
                out.hd_curves[0].evaluate(0.0f),
                out.hd_curves[1].evaluate(0.0f),
                out.hd_curves[2].evaluate(0.0f)
            };
        } else {
            auto unmixer = BaseAwareDyeUnmixer::forBasis(unitDyes, baseSpec, IntegralBasis::StatusA);
            auto res = unmixer.unmixGrossDensity(ladGross, false);
            if (!std::isfinite(res.max_residual_d) || res.max_residual_d > 1e-3) {
                return std::nullopt;
            }
            ladOverride = std::array<float, 3>{
                static_cast<float>(res.analytical_net_d[0]),
                static_cast<float>(res.analytical_net_d[1]),
                static_cast<float>(res.analytical_net_d[2])
            };
        }
    }

    out.material = buildFilmMaterial(out.id, ds, (out.curves_are_status_a || out.curves_exclude_base) ? nullptr : bs, out.hd_curves, false, ladOverride);
    if (out.curves_are_status_a && out.material) {
        out.material->curves_are_status_a = true;
        uint8_t flag = 2;
        out.material->content_hash = fnv1aHashBytes(&flag, sizeof(flag), out.material->content_hash);
    }
    return out;
}

} // namespace film::assets
