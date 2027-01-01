// Run-time film stocks: a stock registered from its stock JSON document at run time must be the
// same stock the offline importer (tools/ffpack_import.py) compiles into the pack.
//
//   1. Field parity: every stock document in the open stock directory is registered under
//      "<id>__rt" and its tables are compared, field by field, with the pack-built stock.
//   2. Render parity: a subset of stocks is developed through the still path with the pack stock
//      and with the run-time stock, on several media and development conditions (16-bit output).
//   3. User-made films: the stock JSON that custom films encode to (tests/fixtures/custom_stocks,
//      written by tools/VogelCustomStockFixtures.swift) registers, renders a sane picture and moves
//      the picture in the direction of the edit.
//   4. Robustness: malformed, incomplete, absurd and oversized documents and id clashes fail with a
//      status and a message, never a crash; replacing or removing a stock under live still, stream
//      and live-scan sessions behaves as film_capi.h documents.
//
// Usage: test_runtime_stocks <full_catalog.ffpack> <metal shader dir> <stock json dir> <custom fixture dir>

#include "test_gpu.hpp"

#include "film/assets/json_value.hpp"
#include "film/assets/pack_loader.hpp"
#include "film/assets/stock_json_import.hpp"
#include "film/capi/film_capi.h"

#include <algorithm>
#include <array>
#include <bit>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <iomanip>
#include <iostream>
#include <map>
#include <optional>
#include <sstream>
#include <string>
#include <vector>

namespace {

using namespace film::assets;
namespace fs = std::filesystem;

int g_failures = 0;

#define EXPECT_TRUE(cond, msg)                                                                   \
    do {                                                                                         \
        if (!(cond)) {                                                                           \
            std::cerr << "[FAIL] " << __FILE__ << ":" << __LINE__ << " (" << (msg)               \
                      << "): condition `" #cond "` failed\n";                                    \
            ++g_failures;                                                                        \
        }                                                                                        \
    } while (0)

std::string readFile(const fs::path& p) {
    std::ifstream f(p, std::ios::binary);
    std::ostringstream s;
    s << f.rdbuf();
    return s.str();
}

std::vector<fs::path> jsonFiles(const fs::path& dir) {
    std::vector<fs::path> out;
    std::error_code ec;
    for (const auto& e : fs::directory_iterator(dir, ec)) {
        if (e.is_regular_file() && e.path().extension() == ".json") out.push_back(e.path());
    }
    std::sort(out.begin(), out.end());
    return out;
}

std::string stockIdOf(const std::string& json) {
    JsonValue doc;
    std::string err;
    if (!JsonValue::parse(json, doc, err)) return {};
    const JsonValue* id = doc.find("id");
    return (id && id->isString()) ? id->string() : std::string();
}

// =================================================================================================
// 1. Field parity
// =================================================================================================

struct FieldStats {
    uint64_t    values = 0;
    uint64_t    differing = 0;
    double      max_abs = 0.0;
    double      max_rel = 0.0;
    uint32_t    max_ulps = 0;
    std::string worst;
};

class FieldComparer {
public:
    std::map<std::string, FieldStats> groups;
    std::vector<std::string>          structural; // Mismatches that are not a number

    void num(const std::string& group, float a, float b, const std::string& where) {
        FieldStats& g = groups[group];
        ++g.values;
        const uint32_t ua = std::bit_cast<uint32_t>(a), ub = std::bit_cast<uint32_t>(b);
        if (ua == ub) return;
        ++g.differing;
        const double abs = std::fabs(static_cast<double>(a) - static_cast<double>(b));
        const double mag = std::max(std::fabs(static_cast<double>(a)), std::fabs(static_cast<double>(b)));
        const double rel = mag > 0.0 ? abs / mag : 0.0;
        const uint32_t ulps = ((ua ^ ub) & 0x80000000u) ? 0xFFFFFFFFu : (ua > ub ? ua - ub : ub - ua);
        if (abs > g.max_abs) {
            g.max_abs = abs;
            std::ostringstream o;
            o << where << " (" << std::setprecision(9) << a << " vs " << b << ")";
            g.worst = o.str();
        }
        g.max_rel  = std::max(g.max_rel, rel);
        g.max_ulps = std::max(g.max_ulps, ulps);
    }
    void same(bool equal, const std::string& what) {
        if (!equal) structural.push_back(what);
    }

    void vec(const std::string& group, const flatbuffers::Vector<float>* a, const flatbuffers::Vector<float>* b,
             const std::string& where) {
        const size_t na = a ? a->size() : 0, nb = b ? b->size() : 0;
        if (na != nb) {
            same(false, where + ": " + std::to_string(na) + " vs " + std::to_string(nb) + " values");
            return;
        }
        for (size_t i = 0; i < na; ++i) num(group, a->Get(i), b->Get(i), where + "[" + std::to_string(i) + "]");
    }

    void spectral(const std::string& group, const SpectralCurve* a, const SpectralCurve* b, const std::string& where) {
        if (!a || !b) {
            same(!a && !b, where + ": present in only one");
            return;
        }
        same(a->source_type() == b->source_type(), where + ": spectral source type");
        const auto* sa = a->source_as_SampledSpec();
        const auto* sb = b->source_as_SampledSpec();
        if (!sa || !sb) {
            same(!sa && !sb, where + ": sampled in only one");
            return;
        }
        num(group, sa->start_nm(), sb->start_nm(), where + ".start_nm");
        num(group, sa->step_nm(), sb->step_nm(), where + ".step_nm");
        vec(group, sa->values(), sb->values(), where + ".values");
    }

    void spectralList(const std::string& group, const flatbuffers::Vector<flatbuffers::Offset<SpectralCurve>>* a,
                      const flatbuffers::Vector<flatbuffers::Offset<SpectralCurve>>* b, const std::string& where) {
        const size_t na = a ? a->size() : 0, nb = b ? b->size() : 0;
        if (na != nb) {
            same(false, where + ": " + std::to_string(na) + " vs " + std::to_string(nb) + " curves");
            return;
        }
        for (size_t i = 0; i < na; ++i) spectral(group, a->Get(i), b->Get(i), where + "[" + std::to_string(i) + "]");
    }

    void points(const flatbuffers::Vector<flatbuffers::Offset<CurvePoint>>* a,
                const flatbuffers::Vector<flatbuffers::Offset<CurvePoint>>* b, const std::string& where) {
        const size_t na = a ? a->size() : 0, nb = b ? b->size() : 0;
        if (na != nb) {
            same(false, where + ": " + std::to_string(na) + " vs " + std::to_string(nb) + " points");
            return;
        }
        for (size_t i = 0; i < na; ++i) {
            num("curves.log_h", a->Get(i)->log_h(), b->Get(i)->log_h(), where + "[" + std::to_string(i) + "].log_h");
            num("curves.density", a->Get(i)->density(), b->Get(i)->density(), where + "[" + std::to_string(i) + "].density");
        }
    }

    // Compares stock `idA` of pack `pa` with stock `idB` of pack `pb`, table by table.
    void stock(const AssetPack* pa, const std::string& idA, const AssetPack* pb, const std::string& idB) {
        const std::string w = idA + ": ";
        const auto* ra = pa->film_stocks()->LookupByKey(idA.c_str());
        const auto* rb = pb->film_stocks()->LookupByKey(idB.c_str());
        if (!ra || !rb) {
            same(false, w + "recipe missing");
            return;
        }
        same(ra->display_name()->str() == rb->display_name()->str(), w + "display_name");
        num("recipe", ra->default_gauge_mm_w(), rb->default_gauge_mm_w(), w + "gauge_w");
        num("recipe", ra->default_gauge_mm_h(), rb->default_gauge_mm_h(), w + "gauge_h");
        same(rb->dye_set_id()->str() == "dyes_" + idB && rb->base_support_id()->str() == "base_" + idB &&
                 rb->optical_stack_id()->str() == "opt_" + idB && rb->sensitometry_id()->str() == "sens_" + idB &&
                 rb->granularity_id()->str() == "grain_" + idB,
             w + "run-time table ids");

        const auto* da = pa->dye_sets()->LookupByKey(ra->dye_set_id()->c_str());
        const auto* db = pb->dye_sets()->LookupByKey(rb->dye_set_id()->c_str());
        const auto* ba = pa->base_supports()->LookupByKey(ra->base_support_id()->c_str());
        const auto* bb = pb->base_supports()->LookupByKey(rb->base_support_id()->c_str());
        const auto* oa = pa->optical_stacks()->LookupByKey(ra->optical_stack_id()->c_str());
        const auto* ob = pb->optical_stacks()->LookupByKey(rb->optical_stack_id()->c_str());
        const auto* sa = pa->sensitometries()->LookupByKey(ra->sensitometry_id()->c_str());
        const auto* sb = pb->sensitometries()->LookupByKey(rb->sensitometry_id()->c_str());
        const auto* ga = pa->granularities()->LookupByKey(ra->granularity_id()->c_str());
        const auto* gb = pb->granularities()->LookupByKey(rb->granularity_id()->c_str());
        if (!da || !db || !ba || !bb || !oa || !ob || !sa || !sb || !ga || !gb) {
            same(false, w + "a referenced table is missing");
            return;
        }

        same(da->polarity() == db->polarity(), w + "dyes.polarity");
        spectralList("dyes", da->unit_dyes(), db->unit_dyes(), w + "unit_dyes");
        spectral("dyes", da->silver_spectrum(), db->silver_spectrum(), w + "silver_spectrum");
        vec("dyes", da->mask_headroom_d(), db->mask_headroom_d(), w + "mask_headroom_d");
        vec("dyes", da->callier_q(), db->callier_q(), w + "callier_q");

        spectral("base", ba->base_mask_spectrum(), bb->base_mask_spectrum(), w + "base_mask_spectrum");
        spectral("base", ba->backing_absorber(), bb->backing_absorber(), w + "backing_absorber");
        num("base", ba->thickness_um(), bb->thickness_um(), w + "thickness_um");
        num("base", ba->refractive_index(), bb->refractive_index(), w + "refractive_index");
        num("base", ba->haze_sigma_mm(), bb->haze_sigma_mm(), w + "haze_sigma_mm");

        vec("optics", oa->emulsion_depths_um(), ob->emulsion_depths_um(), w + "emulsion_depths_um");
        vec("optics", oa->mtf_sigma_mm(), ob->mtf_sigma_mm(), w + "mtf_sigma_mm");
        vec("optics", oa->mtf_secondary_sigma_mm(), ob->mtf_secondary_sigma_mm(), w + "mtf_secondary_sigma_mm");
        vec("optics", oa->mtf_primary_share(), ob->mtf_primary_share(), w + "mtf_primary_share");
        vec("optics", oa->halo_components_mm(), ob->halo_components_mm(), w + "halo_components_mm");
        vec("optics", oa->halo_weights(), ob->halo_weights(), w + "halo_weights");
        vec("optics", oa->halo_strength_rgb(), ob->halo_strength_rgb(), w + "halo_strength_rgb");
        vec("optics", oa->turb_near_sigma_mm(), ob->turb_near_sigma_mm(), w + "turb_near_sigma_mm");
        vec("optics", oa->turb_wide_sigma_mm(), ob->turb_wide_sigma_mm(), w + "turb_wide_sigma_mm");
        vec("optics", oa->turb_near_share(), ob->turb_near_share(), w + "turb_near_share");
        vec("optics", oa->turb_strength_rgb(), ob->turb_strength_rgb(), w + "turb_strength_rgb");
        vec("optics", oa->halo_return_matrix_3x3(), ob->halo_return_matrix_3x3(), w + "halo_return_matrix_3x3");
        same(oa->backing_kind() == ob->backing_kind(), w + "backing_kind");
        vec("optics", oa->halo_stack_params(), ob->halo_stack_params(), w + "halo_stack_params");

        num("sensitometry", sa->iso(), sb->iso(), w + "iso");
        num("sensitometry", sa->reference_illuminant_kelvin(), sb->reference_illuminant_kelvin(), w + "kelvin");
        num("sensitometry", sa->reciprocity_threshold_s(), sb->reciprocity_threshold_s(), w + "reciprocity_threshold_s");
        num("sensitometry", sa->reciprocity_exponent(), sb->reciprocity_exponent(), w + "reciprocity_exponent");
        spectralList("spectral_sensitivities", sa->spectral_sensitivities(), sb->spectral_sensitivities(),
                     w + "spectral_sensitivities");
        const auto* ca = sa->conditions();
        const auto* cb = sb->conditions();
        const size_t nca = ca ? ca->size() : 0, ncb = cb ? cb->size() : 0;
        same(nca == ncb, w + "condition count");
        for (size_t i = 0; i < std::min(nca, ncb); ++i) {
            const auto* x = ca->Get(i);
            const auto* y = cb->Get(i);
            const std::string cw = w + "conditions[" + std::to_string(i) + "]";
            num("conditions", x->push_pull_stops(), y->push_pull_stops(), cw + ".stops");
            num("conditions", x->adjacency_radius_mm(), y->adjacency_radius_mm(), cw + ".adjacency_radius_mm");
            num("conditions", x->adjacency_strength(), y->adjacency_strength(), cw + ".adjacency_strength");
            num("conditions", x->grain_strength_override(), y->grain_strength_override(), cw + ".grain_strength_override");
            num("conditions", x->grain_size_mm_override(), y->grain_size_mm_override(), cw + ".grain_size_mm_override");
            num("conditions", x->grain_fog_density_override(), y->grain_fog_density_override(), cw + ".grain_fog_density_override");
            num("conditions", x->adjacency_strength_override(), y->adjacency_strength_override(), cw + ".adjacency_strength_override");
            vec("conditions", x->grain_layer_weights_override(), y->grain_layer_weights_override(), cw + ".grain_layer_weights_override");
            vec("conditions", x->dir_matrix_3x3(), y->dir_matrix_3x3(), cw + ".dir_matrix_3x3");
            vec("conditions", x->dir_release_kappa(), y->dir_release_kappa(), cw + ".dir_release_kappa");
            vec("conditions", x->dir_release_gamma(), y->dir_release_gamma(), cw + ".dir_release_gamma");
            const size_t nxa = x->curves() ? x->curves()->size() : 0, nya = y->curves() ? y->curves()->size() : 0;
            same(nxa == nya, cw + ": curve count");
            for (size_t k = 0; k < std::min(nxa, nya); ++k) {
                const auto* p = x->curves()->Get(k);
                const auto* q = y->curves()->Get(k);
                const std::string kw = cw + ".curves[" + std::to_string(k) + "]";
                same(p->layer() == q->layer(), kw + ".layer");
                same(p->basis() == q->basis(), kw + ".basis");
                num("conditions", p->toe_slope(), q->toe_slope(), kw + ".toe_slope");
                num("conditions", p->shoulder_slope(), q->shoulder_slope(), kw + ".shoulder_slope");
                points(p->points(), q->points(), kw + ".points");
            }
            const size_t ndca = x->donor_curves() ? x->donor_curves()->size() : 0;
            const size_t ndcb = y->donor_curves() ? y->donor_curves()->size() : 0;
            same(ndca == ndcb, cw + ": donor_curves count");
            for (size_t k = 0; k < std::min(ndca, ndcb); ++k) {
                const auto* p = x->donor_curves()->Get(k);
                const auto* q = y->donor_curves()->Get(k);
                const std::string kw = cw + ".donor_curves[" + std::to_string(k) + "]";
                same(p->layer() == q->layer(), kw + ".layer");
                same(p->basis() == q->basis(), kw + ".basis");
                points(p->points(), q->points(), kw + ".points");
            }
        }
        const size_t nda = sa->donor_layers() ? sa->donor_layers()->size() : 0;
        const size_t ndb = sb->donor_layers() ? sb->donor_layers()->size() : 0;
        same(nda == ndb, w + "donor_layers count");
        for (size_t i = 0; i < std::min(nda, ndb); ++i) {
            const auto* da = sa->donor_layers()->Get(i);
            const auto* db = sb->donor_layers()->Get(i);
            const std::string dw = w + "donor_layers[" + std::to_string(i) + "]";
            same((da->name() ? da->name()->str() : "") == (db->name() ? db->name()->str() : ""), dw + ".name");
            spectral("donor_layers", da->spectral_sensitivity(), db->spectral_sensitivity(), dw + ".sensitivity");
            vec("donor_layers", da->inhibition(), db->inhibition(), dw + ".inhibition");
            num("donor_layers", da->release_kappa(), db->release_kappa(), dw + ".release_kappa");
            num("donor_layers", da->release_gamma(), db->release_gamma(), dw + ".release_gamma");
            if (da->curve() && db->curve()) {
                points(da->curve()->points(), db->curve()->points(), dw + ".curve");
            } else {
                same(!da->curve() && !db->curve(), dw + ".curve presence");
            }
        }

        num("grain", ga->rms_at_d1(), gb->rms_at_d1(), w + "rms_at_d1");
        num("grain", ga->clump_radius_mm(), gb->clump_radius_mm(), w + "clump_radius_mm");
        num("grain", ga->mottle_share(), gb->mottle_share(), w + "mottle_share");
        num("grain", ga->mottle_radius_ratio(), gb->mottle_radius_ratio(), w + "mottle_radius_ratio");
        num("grain", ga->luma_corr_share(), gb->luma_corr_share(), w + "luma_corr_share");
        vec("grain", ga->layer_weights(), gb->layer_weights(), w + "layer_weights");
        same((ga->density_response_curve() ? ga->density_response_curve()->size() : 0) ==
                 (gb->density_response_curve() ? gb->density_response_curve()->size() : 0),
             w + "density_response_curve");
        same(ga->density_law() == gb->density_law(), w + "density_law");
        num("grain", ga->fog_density(), gb->fog_density(), w + "fog_density");
        vec("grain", ga->density_profile(), gb->density_profile(), w + "density_profile");
        num("grain", ga->reversal_exponent(), gb->reversal_exponent(), w + "reversal_exponent");
        num("grain", ga->reversal_shoulder(), gb->reversal_shoulder(), w + "reversal_shoulder");
        num("grain", ga->crystal_radius_span(), gb->crystal_radius_span(), w + "crystal_radius_span");
        vec("grain", ga->crystal_sublayer_shares(), gb->crystal_sublayer_shares(), w + "crystal_sublayer_shares");
        num("grain", ga->crystal_coating_scale(), gb->crystal_coating_scale(), w + "crystal_coating_scale");
        same(ga->read_basis() == gb->read_basis(), w + "read_basis");
    }
};

double median(std::vector<double> v) {
    if (v.empty()) return 0.0;
    std::sort(v.begin(), v.end());
    const size_t n = v.size();
    return (n % 2) ? v[n / 2] : 0.5 * (v[n / 2 - 1] + v[n / 2]);
}

void testCatalogueFieldParity(const std::string& pack_path, const fs::path& stocks_dir) {
    std::cout << "--- 1. Field parity: every stock JSON registered at run time vs the pack-built stock ---\n";
    auto pack = AssetPackView::loadFile(pack_path);
    EXPECT_TRUE(pack.has_value(), "load full catalogue pack");
    if (!pack) return;

    FieldComparer cmp;
    std::map<std::string, int> ignoredFields;
    std::vector<double> addMs, importMs;
    std::string slowestId;
    double slowestMs = 0.0;
    size_t compared = 0;
    for (const fs::path& path : jsonFiles(stocks_dir)) {
        const std::string json = readFile(path);
        const std::string id = stockIdOf(json);
        EXPECT_TRUE(!id.empty(), "stock document has an id: " + path.filename().string());
        if (id.empty()) continue;
        EXPECT_TRUE(pack->resolveFilmStock(id).has_value(), "pack holds stock " + id);

        // The importer alone, then the whole registration (import, verify, trial resolve).
        const auto t0 = std::chrono::steady_clock::now();
        const auto imported = importFilmStockJson(json, id + "__probe");
        const auto t1 = std::chrono::steady_clock::now();
        const auto added = pack->addFilmStockJson(json, id + "__rt");
        const auto t2 = std::chrono::steady_clock::now();
        EXPECT_TRUE(imported.ok, "import " + id + ": " + imported.error);
        EXPECT_TRUE(added.ok, "register " + id + "__rt: " + added.error);
        if (!added.ok) continue;
        for (const auto& f : added.ignored_fields) ++ignoredFields[f];
        JsonValue doc;
        std::string perr;
        if (JsonValue::parse(json, doc, perr)) {
            for (const auto& [key, value] : doc.members()) {
                EXPECT_TRUE(classifyStockJsonField(key) != StockJsonField::Unknown,
                            id + ": field '" + key + "' is classified by the importer");
            }
        }
        importMs.push_back(std::chrono::duration<double, std::milli>(t1 - t0).count());
        const double ms = std::chrono::duration<double, std::milli>(t2 - t1).count();
        addMs.push_back(ms);
        if (ms > slowestMs) { slowestMs = ms; slowestId = id; }

        const auto entry = pack->runtimeStocks()->find(id + "__rt");
        EXPECT_TRUE(entry && entry->root, "registry entry for " + id);
        if (!entry || !entry->root) continue;
        cmp.stock(pack->root(), id, entry->root, id + "__rt");

        // Both resolve, and every development condition the pack offers resolves the same way.
        const auto rp = pack->resolveFilmStock(id);
        const auto rr = pack->resolveFilmStock(id + "__rt");
        EXPECT_TRUE(rp && rr && rp->material && rr->material, "resolve " + id + " and its run-time copy");
        if (rp && rr) {
            EXPECT_TRUE(rp->runtime_revision == 0 && rr->runtime_revision != 0, "runtime_revision marks only the run-time copy");
            EXPECT_TRUE(rp->material->content_hash != rr->material->content_hash,
                        "run-time copy's material hash is salted with its revision");
            EXPECT_TRUE(pack->isRuntimeFilmStock(id + "__rt") && !pack->isRuntimeFilmStock(id), "isRuntimeFilmStock");
        }
        ++compared;
    }
    EXPECT_TRUE(compared >= 50, "compared the whole catalogue");

    // Control: the comparer does see a different stock as different.
    if (const auto other = pack->runtimeStocks()->find("portra400__rt")) {
        FieldComparer control;
        control.stock(pack->root(), "gold200", other->root, "portra400__rt");
        uint64_t differing = 0;
        for (const auto& kv : control.groups) differing += kv.second.differing;
        EXPECT_TRUE(differing > 1000, "comparer control: gold200 and portra400 differ");
    }

    std::cout << "  stocks compared: " << compared << "\n";
    std::cout << "  " << std::left << std::setw(24) << "field group" << std::right << std::setw(9) << "values"
              << std::setw(10) << "differ" << std::setw(14) << "max |abs|" << std::setw(14) << "max rel"
              << std::setw(10) << "max ulp" << "\n";
    for (const auto& [name, g] : cmp.groups) {
        std::cout << "  " << std::left << std::setw(24) << name << std::right << std::setw(9) << g.values
                  << std::setw(10) << g.differing << std::setw(14) << std::setprecision(3) << g.max_abs
                  << std::setw(14) << g.max_rel << std::setw(10) << g.max_ulps << "\n";
        if (g.differing) std::cout << "      worst: " << g.worst << "\n";
        // The importer port reproduces the reference's arithmetic; the only expected deviation is a
        // final float32 rounding (one unit in the last place) where the two narrowing paths differ.
        EXPECT_TRUE(g.max_ulps <= 1, "field group '" + name + "' agrees to float rounding");
    }
    for (const std::string& s : cmp.structural) std::cerr << "  structural mismatch: " << s << "\n";
    EXPECT_TRUE(cmp.structural.empty(), "no structural mismatches");

    std::cout << "  fields the importer (like the offline importer) ignores, with the number of stocks using them:\n   ";
    for (const auto& [f, n] : ignoredFields) std::cout << " " << f << " (" << n << ")";
    std::cout << "\n";
    std::cout << std::fixed << std::setprecision(2)
              << "  registration time (import + verify + trial resolve): median " << median(addMs)
              << " ms, slowest " << slowestMs << " ms (" << slowestId << "); importer alone: median "
              << median(importMs) << " ms\n" << std::defaultfloat;
}

// =================================================================================================
// Shared rendering helpers (C API, still path)
// =================================================================================================

constexpr uint32_t kW = 192, kH = 128;

// A deterministic linear Rec.2020 scene: grey ramp, colour patches, sky and deep shadows.
std::vector<float> makeScene() {
    std::vector<float> pix(static_cast<size_t>(kW) * kH * 4u, 1.0f);
    const float patches[8][3] = {{0.40f, 0.05f, 0.04f}, {0.05f, 0.30f, 0.06f}, {0.04f, 0.06f, 0.35f},
                                 {0.45f, 0.38f, 0.05f}, {0.06f, 0.30f, 0.34f}, {0.36f, 0.08f, 0.30f},
                                 {0.30f, 0.20f, 0.14f}, {0.18f, 0.18f, 0.18f}};
    for (uint32_t y = 0; y < kH; ++y) {
        for (uint32_t x = 0; x < kW; ++x) {
            float* p = &pix[(static_cast<size_t>(y) * kW + x) * 4u];
            const float fx = (static_cast<float>(x) + 0.5f) / kW;
            if (y < kH / 4) {            // Grey ramp, 9 stops
                const float v = 0.18f * std::exp2(-6.0f + 9.0f * fx);
                p[0] = p[1] = p[2] = v;
            } else if (y < kH / 2) {     // Colour patches
                const int i = std::min(7, static_cast<int>(fx * 8.0f));
                p[0] = patches[i][0]; p[1] = patches[i][1]; p[2] = patches[i][2];
            } else {                     // Bright sky to deep shadow
                const float fy = (static_cast<float>(y - kH / 2) + 0.5f) / (kH / 2);
                const float t = std::exp2(2.0f - 9.0f * fy);
                p[0] = t * (0.55f + 0.25f * fx);
                p[1] = t * 0.65f;
                p[2] = t * (0.95f - 0.3f * fx);
            }
            p[3] = 1.0f;
        }
    }
    return pix;
}

struct Renderer {
    ff_context_t       ctx = nullptr;
    ff_session_still_t still = nullptr;
    ff_surface_t       input = nullptr;
    ff_surface_t       out16 = nullptr;
    ff_surface_t       out32 = nullptr;
    ff_surface_t       out8 = nullptr; // Stream sessions deliver 8-bit

    bool open(const std::string& pack_path, const std::string& shader_dir) {
        ff_context_desc_t cd{};
        cd.backend             = test_gpu_backend(shader_dir.c_str());
        cd.compiled_shader_dir = shader_dir.c_str();
        cd.initial_pack_path   = pack_path.c_str();
        if (ff_context_create(&cd, &ctx) != FF_OK || !ctx) return false;
        if (ff_session_still_create(ctx, 512u, &still) != FF_OK) return false;
        const auto scene = makeScene();
        ff_host_buffer_view_t in{const_cast<float*>(scene.data()), kW, kH, kW * 16u, FF_FMT_RGBA32_FLOAT, 0};
        if (ff_surface_upload_host(ctx, &in, &input) != FF_OK) return false;
        if (ff_surface_create(ctx, kW, kH, FF_FMT_RGBA16_UNORM, FF_USAGE_RENDER_TARGET | FF_USAGE_COPY_SRC, &out16) != FF_OK) return false;
        if (ff_surface_create(ctx, kW, kH, FF_FMT_RGBA32_FLOAT, FF_USAGE_RENDER_TARGET | FF_USAGE_COPY_SRC, &out32) != FF_OK) return false;
        if (ff_surface_create(ctx, kW, kH, FF_FMT_RGBA8_UNORM, FF_USAGE_RENDER_TARGET | FF_USAGE_COPY_SRC, &out8) != FF_OK) return false;
        return true;
    }
    ~Renderer() {
        if (ctx) {
            if (out8) ff_surface_destroy(ctx, out8);
            if (out32) ff_surface_destroy(ctx, out32);
            if (out16) ff_surface_destroy(ctx, out16);
            if (input) ff_surface_destroy(ctx, input);
        }
        if (still) ff_session_still_destroy(still);
        if (ctx) ff_context_destroy(ctx);
    }

    static ff_graph_desc_t desc(const char* stock, ff_medium_kind_t medium, const char* print, float push) {
        ff_graph_desc_t g{};
        ff_graph_desc_init_default(&g);
        g.stock_id          = stock;
        g.medium            = medium;
        g.print_or_paper_id = print;
        g.push_pull_stops   = push;
        g.frame_seed        = 7u;
        return g;
    }

    std::optional<std::vector<uint16_t>> render16(const ff_graph_desc_t& g, ff_session_still_t session = nullptr) {
        if (ff_still_render(session ? session : still, input, 0x5EED0001ull, &g, nullptr, out16, nullptr) != FF_OK) {
            return std::nullopt;
        }
        std::vector<uint16_t> px(static_cast<size_t>(kW) * kH * 4u);
        ff_host_buffer_view_t v{px.data(), kW, kH, kW * 8u, FF_FMT_RGBA16_UNORM, 1};
        if (ff_surface_readback_host(ctx, out16, &v) != FF_OK) return std::nullopt;
        return px;
    }
    std::optional<std::vector<float>> render32(const ff_graph_desc_t& g) {
        if (ff_still_render(still, input, 0x5EED0001ull, &g, nullptr, out32, nullptr) != FF_OK) return std::nullopt;
        std::vector<float> px(static_cast<size_t>(kW) * kH * 4u);
        ff_host_buffer_view_t v{px.data(), kW, kH, kW * 16u, FF_FMT_RGBA32_FLOAT, 1};
        if (ff_surface_readback_host(ctx, out32, &v) != FF_OK) return std::nullopt;
        return px;
    }
};

int maxCodeDiff(const std::vector<uint16_t>& a, const std::vector<uint16_t>& b) {
    int m = 0;
    for (size_t i = 0; i < a.size(); ++i) {
        if ((i & 3u) == 3u) continue; // alpha
        m = std::max(m, std::abs(static_cast<int>(a[i]) - static_cast<int>(b[i])));
    }
    return m;
}

std::string lastError() {
    const char* e = ff_last_error_message();
    return e ? std::string(e) : std::string();
}

// =================================================================================================
// 2. Render parity
// =================================================================================================

struct RenderCase { const char* stock; float push; };

void testRenderParity(const std::string& pack_path, const std::string& shader_dir, const fs::path& stocks_dir) {
    std::cout << "--- 2. Render parity: pack stock vs run-time stock through the still path (16-bit) ---\n";
    Renderer r;
    EXPECT_TRUE(r.open(pack_path, shader_dir), "open renderer: " + lastError());
    if (!r.ctx) return;

    // Negatives (separated base, sampled; analytic with a secondary component; generated), slides
    // (sampled, generated, instant reflection print), monochrome (measured, sampled, generated),
    // with push/pull conditions where the stock defines them.
    const std::vector<RenderCase> cases = {
        {"vision500t", 0.0f},  {"vision500t", -1.0f},     {"portra400", 2.0f},       {"cinestill400d", 1.0f},
        {"lomochromepurple", 0.0f}, {"example-negative-400", 0.0f}, {"aerocolor2460", 4.0f},
        {"provia100f", 1.0f},  {"velvia50", 0.0f},        {"kodachrome64", 0.0f},    {"instaxmini", 0.0f},
        {"example-reversal-64", 0.0f}, {"hp5plus400", 2.0f}, {"trix400", 0.0f},      {"delta3200", -2.0f},
        {"example-monochrome-100", 0.0f},
    };
    std::map<std::string, bool> registered;
    int worst = 0;
    std::string worstCase;
    size_t renders = 0;
    for (const RenderCase& c : cases) {
        const std::string rt = std::string(c.stock) + "__rt";
        if (!registered[c.stock]) {
            const std::string json = readFile(stocks_dir / (std::string(c.stock) + ".json"));
            const ff_status_t st = ff_pack_add_stock_json(r.ctx, json.data(), json.size(), rt.c_str());
            EXPECT_TRUE(st == FF_OK, "ff_pack_add_stock_json " + rt + ": " + lastError());
            EXPECT_TRUE(ff_pack_has_stock(r.ctx, rt.c_str()) == 1 && ff_pack_stock_is_runtime(r.ctx, rt.c_str()) == 1,
                        "registered stock visible through ff_pack_has_stock");
            registered[c.stock] = true;
        }
        const bool mono = std::strstr(c.stock, "monochrome") || std::strcmp(c.stock, "hp5plus400") == 0 ||
                          std::strcmp(c.stock, "trix400") == 0 || std::strcmp(c.stock, "delta3200") == 0;
        struct Medium { ff_medium_kind_t kind; const char* id; const char* label; };
        const std::vector<Medium> media = {
            {FF_MEDIUM_DIRECT_VIEW, nullptr, "screen"},
            {FF_MEDIUM_DIGITAL_OUTPUT, nullptr, "digital"},
            {FF_MEDIUM_TRANSMISSION_PRINT, "vision2383", "2383"},
            mono ? Medium{FF_MEDIUM_REFLECTION_PAPER_VC, "vc_bw_multigrade", "vc paper"}
                 : Medium{FF_MEDIUM_REFLECTION_PAPER_COLOR, "ektacolor-edge", "edge paper"},
        };
        std::ostringstream line;
        line << "  " << std::left << std::setw(24) << c.stock << " push " << std::setw(3) << c.push << ":";
        for (const Medium& m : media) {
            const auto a = r.render16(Renderer::desc(c.stock, m.kind, m.id, c.push));
            const auto b = r.render16(Renderer::desc(rt.c_str(), m.kind, m.id, c.push));
            EXPECT_TRUE(a && b, std::string("render ") + c.stock + " on " + m.label + ": " + lastError());
            if (!a || !b) continue;
            const int d = maxCodeDiff(*a, *b);
            ++renders;
            line << "  " << m.label << " " << d;
            if (d > worst) { worst = d; worstCase = std::string(c.stock) + " on " + m.label; }
            EXPECT_TRUE(d <= 1, std::string(c.stock) + " on " + m.label + ": run-time render within 1 code value of the pack's");
        }
        std::cout << line.str() << "\n";
    }
    std::cout << "  renders compared: " << renders << " pairs; worst difference " << worst << " of 65535"
              << (worst ? " (" + worstCase + ")" : std::string()) << "\n";
}

// =================================================================================================
// 3. User-made films
// =================================================================================================

struct Stats {
    double mean[3]{}, min[3]{}, max[3]{};
    bool   finite = true;
    double lumaStd = 0.0;
};

Stats stats(const std::vector<float>& px, uint32_t y0 = 0, uint32_t y1 = kH, uint32_t x0 = 0, uint32_t x1 = kW) {
    Stats s;
    for (int c = 0; c < 3; ++c) { s.min[c] = 1e30; s.max[c] = -1e30; }
    double n = 0.0, lsum = 0.0, lsum2 = 0.0;
    for (uint32_t y = y0; y < y1; ++y) {
        for (uint32_t x = x0; x < x1; ++x) {
            const float* p = &px[(static_cast<size_t>(y) * kW + x) * 4u];
            for (int c = 0; c < 3; ++c) {
                if (!std::isfinite(p[c])) s.finite = false;
                s.mean[c] += p[c];
                s.min[c] = std::min(s.min[c], static_cast<double>(p[c]));
                s.max[c] = std::max(s.max[c], static_cast<double>(p[c]));
            }
            const double l = 0.2627 * p[0] + 0.6780 * p[1] + 0.0593 * p[2];
            lsum += l;
            lsum2 += l * l;
            n += 1.0;
        }
    }
    for (int c = 0; c < 3; ++c) s.mean[c] /= n;
    s.lumaStd = std::sqrt(std::max(0.0, lsum2 / n - (lsum / n) * (lsum / n)));
    return s;
}

double luma(const Stats& s) { return 0.2627 * s.mean[0] + 0.6780 * s.mean[1] + 0.0593 * s.mean[2]; }

// Mean luma of one colour patch (row band kH/4..kH/2, patch i of 8), inset to avoid edges.
double patchLuma(const std::vector<float>& px, int i) {
    const uint32_t x0 = static_cast<uint32_t>(i) * kW / 8 + 4, x1 = static_cast<uint32_t>(i + 1) * kW / 8 - 4;
    return luma(stats(px, kH / 4 + 6, kH / 2 - 6, x0, x1));
}

// Mid-tone contrast of the grey ramp: the log10 ratio of the output luma of a lighter and a darker
// mid-tone step (2.25 stops apart in the scene), away from the clipped ends.
double rampContrast(const std::vector<float>& px) {
    const double light = luma(stats(px, 4, kH / 4 - 4, kW * 5 / 8, kW * 6 / 8));
    const double dark  = luma(stats(px, 4, kH / 4 - 4, kW * 3 / 8, kW * 4 / 8));
    return std::log10(std::max(light, 1e-6) / std::max(dark, 1e-6));
}

// Local noise in a flat mid-grey patch: luma std-dev.
double flatNoise(const std::vector<float>& px) {
    return stats(px, kH / 4 + 6, kH / 2 - 6, 7 * kW / 8 + 4, kW - 4).lumaStd;
}

std::string fmt(const Stats& s) {
    std::ostringstream o;
    o << std::fixed << std::setprecision(3) << "mean " << s.mean[0] << "/" << s.mean[1] << "/" << s.mean[2]
      << " min " << s.min[0] << "/" << s.min[1] << "/" << s.min[2] << " max " << s.max[0] << "/" << s.max[1]
      << "/" << s.max[2];
    return o.str();
}

void testCustomFilms(const std::string& pack_path, const std::string& shader_dir, const fs::path& fixtures) {
    std::cout << "--- 3. User-made films (stock JSON encoded from CustomStockDraft) ---\n";
    const auto files = jsonFiles(fixtures);
    EXPECT_TRUE(files.size() >= 9, "custom stock fixtures present");
    Renderer r;
    EXPECT_TRUE(r.open(pack_path, shader_dir), "open renderer: " + lastError());
    if (!r.ctx) return;

    std::map<std::string, std::vector<float>> digital, print, screen;
    for (const fs::path& f : files) {
        const std::string json = readFile(f);
        const std::string name = f.stem().string();
        // What the importer accepted and what it explicitly set aside.
        const auto imported = importFilmStockJson(json);
        EXPECT_TRUE(imported.ok, name + ": " + imported.error);
        const ff_status_t st = ff_pack_add_stock_json(r.ctx, json.data(), json.size(), nullptr);
        EXPECT_TRUE(st == FF_OK, "register " + name + ": " + lastError());
        if (st != FF_OK) continue;
        const std::string id = imported.stock_id;
        const bool mono = name.rfind("monochrome", 0) == 0;
        const auto d = r.render32(Renderer::desc(id.c_str(), FF_MEDIUM_DIGITAL_OUTPUT, nullptr, 0.0f));
        const auto p = r.render32(Renderer::desc(id.c_str(), mono ? FF_MEDIUM_REFLECTION_PAPER_VC : FF_MEDIUM_TRANSMISSION_PRINT,
                                                 mono ? "vc_bw_multigrade" : "vision2383", 0.0f));
        EXPECT_TRUE(d && p, "render " + name + ": " + lastError());
        if (!d || !p) continue;
        digital[name] = *d;
        print[name] = *p;
        if (const auto v = r.render32(Renderer::desc(id.c_str(), FF_MEDIUM_DIRECT_VIEW, nullptr, 0.0f))) screen[name] = *v;
        for (const auto* img : {&*d, &*p}) {
            const Stats s = stats(*img);
            const bool sane = s.finite && luma(s) > 0.05 && luma(s) < 0.95 &&
                              *std::max_element(s.max, s.max + 3) - *std::min_element(s.min, s.min + 3) > 0.3;
            std::cout << "  " << std::left << std::setw(32) << name << (img == &*d ? " digital " : " print   ")
                      << fmt(s) << (s.finite ? "" : " NON-FINITE") << "\n";
            EXPECT_TRUE(sane, name + ": a finite picture, neither black nor white, with tonal range");
        }
        for (const auto& w : imported.warnings) std::cout << "    importer: " << w << "\n";
        JsonValue doc;
        std::string perr;
        EXPECT_TRUE(JsonValue::parse(json, doc, perr), name + " parses");
        for (const auto& [key, value] : doc.members()) {
            const StockJsonField cls = classifyStockJsonField(key);
            // Everything a custom film encodes is either used, plain metadata, or named as ignored.
            EXPECT_TRUE(cls != StockJsonField::Unknown, name + ": field '" + key + "' is classified by the importer");
            if (cls == StockJsonField::NotModelled && !value.isNull()) {
                EXPECT_TRUE(std::find(imported.ignored_fields.begin(), imported.ignored_fields.end(), key) !=
                                imported.ignored_fields.end(),
                            name + ": ignored field '" + key + "' is reported");
            }
        }
    }

    auto have = [&](const char* a, const char* b) { return digital.count(a) && digital.count(b); };
    std::cout << std::fixed << std::setprecision(4);
    if (have("color-negative-base", "color-negative-contrast-edited")) {
        // Contrast x1.35 on a negative: a harder print.
        const double base = rampContrast(print["color-negative-base"]);
        const double edit = rampContrast(print["color-negative-contrast-edited"]);
        std::cout << "  negative contrast x1.35: grey-ramp mid-tone print contrast (log10) " << base << " -> " << edit << "\n";
        EXPECT_TRUE(edit > base * 1.1, "a harder negative prints with more contrast");
    }
    if (have("color-reversal-base", "color-reversal-contrast-edited")) {
        // Contrast x0.7 on a slide: a flatter transparency on the light box. (The digital
        // reference rescales each stock's density range, so it is not the place to look.)
        const double base = rampContrast(screen["color-reversal-base"]);
        const double edit = rampContrast(screen["color-reversal-contrast-edited"]);
        std::cout << "  slide contrast x0.7: grey-ramp mid-tone contrast on screen (log10) " << base << " -> " << edit << "\n";
        EXPECT_TRUE(edit < base * 0.9, "a softer slide has less contrast");
    }
    if (have("monochrome-base", "monochrome-red-edited")) {
        // Red-weighted panchromatic response: the red patch lightens against the blue one.
        const auto& b = digital["monochrome-base"];
        const auto& e = digital["monochrome-red-edited"];
        const double baseGap = patchLuma(b, 0) - patchLuma(b, 2);
        const double editGap = patchLuma(e, 0) - patchLuma(e, 2);
        std::cout << "  monochrome red-weighted: red-minus-blue patch luma " << baseGap << " -> " << editGap << "\n";
        EXPECT_TRUE(editGap > baseGap + 0.02, "a red-sensitive film renders red lighter than blue");
    }
    if (have("monochrome-base", "monochrome-grain-edited")) {
        const double base = flatNoise(digital["monochrome-base"]);
        const double edit = flatNoise(digital["monochrome-grain-edited"]);
        std::cout << "  monochrome grain x3: flat-patch luma noise " << base << " -> " << edit << "\n";
        EXPECT_TRUE(edit > base * 1.5, "a grainier film shows more grain");
    }
    std::cout << std::defaultfloat;
}

// =================================================================================================
// 4. Robustness
// =================================================================================================

std::string replaceAll(std::string s, const std::string& from, const std::string& to) {
    for (size_t p = s.find(from); p != std::string::npos; p = s.find(from, p + to.size())) s.replace(p, from.size(), to);
    return s;
}

// Adds (or, since the last occurrence of a key wins, overrides) a top-level field.
std::string withField(const std::string& doc, const std::string& key, const std::string& value) {
    const size_t close = doc.rfind('}');
    return doc.substr(0, close) + ", \"" + key + "\": " + value + doc.substr(close);
}

void testMalformedDocuments(const std::string& pack_path, const std::string& shader_dir, const fs::path& stocks_dir) {
    std::cout << "--- 4a. Malformed, incomplete, absurd and oversized documents; id clashes ---\n";
    Renderer r;
    EXPECT_TRUE(r.open(pack_path, shader_dir), "open renderer: " + lastError());
    if (!r.ctx) return;

    const std::string good = readFile(stocks_dir / "example-negative-400.json");
    const std::string goodMono = readFile(stocks_dir / "example-monochrome-100.json");
    EXPECT_TRUE(!good.empty() && !goodMono.empty(), "example documents present");

    struct Bad { std::string name; std::string doc; };
    std::vector<Bad> bad = {
        {"not JSON", "film stock"},
        {"unterminated object", "{\"id\": \"x\""},
        {"truncated document", good.substr(0, good.size() / 2)},
        {"trailing content", good + " {}"},
        {"top-level array", "[1, 2, 3]"},
        {"empty object", "{}"},
        {"deep nesting", std::string(100000, '[') + std::string(100000, ']')},
        {"number overflow", replaceAll(good, "\"grainStrength\"", "\"grainStrength\": 1e999, \"x\"")},
        {"comment", "// stock\n" + good},
        {"single quotes", replaceAll(good, "\"id\"", "'id'")},
        {"invalid escape", replaceAll(good, "\"name\": \"", "\"name\": \"\\q")},
        {"control char in string", replaceAll(good, "\"name\": \"", std::string("\"name\": \"\x01"))},
        {"lone surrogate", replaceAll(good, "\"name\": \"", "\"name\": \"\\ud800")},
        {"id not a string", replaceAll(good, "\"id\": \"example-negative-400\"", "\"id\": 400")},
        {"missing spectral", replaceAll(good, "\"spectral\"", "\"spectralX\"")},
        {"missing curves", replaceAll(good, "\"curves\"", "\"curvesX\"")},
        {"unknown spectral kind", replaceAll(good, "\"kind\": \"color\"", "\"kind\": \"rainbow\"")},
        {"curve field a string", replaceAll(good, "\"gamma\": ", "\"gamma\": \"steep\", \"x\": ")},
        {"schema version 99", replaceAll(good, "\"schemaVersion\": 1", "\"schemaVersion\": 99")},
        {"zero illuminant", withField(good, "referenceIlluminantKelvin", "1")},
        {"absurd minimum density", replaceAll(good, "\"dMin\": ", "\"dMin\": 1e30, \"x\": ")},
        {"absurd contrast", replaceAll(good, "\"gamma\": ", "\"gamma\": 5e6, \"x\": ")},
        {"absurd diffusion", withField(good, "emulsionDiffusionMM", "[900, 900, 900]")},
        {"absurd halation", withField(good, "halationStrength", "[1e9, 0, 0]")},
        {"short coupler matrix", withField(good, "couplerInhibition", "[[0.1, 0.2]]")},
        {"zero sensitivity", replaceAll(goodMono, "\"rgbWeights\": [", "\"rgbWeights\": [0, 0, 0], \"x\": [")},
        {"oversized document", std::string(film::assets::kMaxStockJsonBytes + 16, ' ') + good},
        {"huge array", "{\"id\": \"huge\", \"curves\": [" + [] {
             std::string s;
             s.reserve(3'000'000);
             for (int i = 0; i < 1'000'000; ++i) s += "0,";
             return s + "0]}";
         }()},
    };
    for (const Bad& b : bad) {
        const auto t0 = std::chrono::steady_clock::now();
        const ff_status_t st = ff_pack_add_stock_json(r.ctx, b.doc.data(), b.doc.size(), "bad-stock");
        const double ms = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t0).count();
        const std::string msg = lastError();
        std::cout << "  " << std::left << std::setw(26) << b.name << " -> status " << st << " (" << std::fixed
                  << std::setprecision(1) << ms << " ms): " << msg.substr(0, 150) << std::defaultfloat << "\n";
        EXPECT_TRUE(st == FF_ERR_PACK_INVALID, b.name + ": rejected as an invalid document");
        EXPECT_TRUE(!msg.empty(), b.name + ": explained through ff_last_error_message");
        EXPECT_TRUE(ff_pack_has_stock(r.ctx, "bad-stock") == 0, b.name + ": nothing registered");
    }

    // Argument and id errors.
    EXPECT_TRUE(ff_pack_add_stock_json(nullptr, good.data(), good.size(), nullptr) == FF_ERR_INVALID_ARG, "null context");
    EXPECT_TRUE(ff_pack_add_stock_json(r.ctx, nullptr, 10, nullptr) == FF_ERR_INVALID_ARG, "null document");
    EXPECT_TRUE(ff_pack_add_stock_json(r.ctx, good.data(), 0, nullptr) == FF_ERR_INVALID_ARG, "empty document");
    EXPECT_TRUE(ff_pack_add_stock_json(r.ctx, good.data(), good.size(), nullptr) == FF_ERR_INVALID_ARG &&
                    lastError().find("mounted pack") != std::string::npos,
                "a pack stock's own id cannot be registered: " + lastError());
    EXPECT_TRUE(ff_pack_add_stock_json(r.ctx, good.data(), good.size(), "generic-negative") == FF_ERR_INVALID_ARG,
                "reserved id refused");
    EXPECT_TRUE(ff_pack_add_stock_json(r.ctx, good.data(), good.size(), "line\nbreak") == FF_ERR_INVALID_ARG,
                "id with a control character refused: " + lastError());
    EXPECT_TRUE(ff_pack_add_stock_json(r.ctx, good.data(), good.size(), std::string(300, 'a').c_str()) == FF_ERR_INVALID_ARG,
                "over-long id refused");
    EXPECT_TRUE(ff_pack_add_stock_json(r.ctx, good.data(), good.size(), "dup-stock") == FF_OK, "first registration");
    EXPECT_TRUE(ff_pack_add_stock_json(r.ctx, goodMono.data(), goodMono.size(), "dup-stock") == FF_ERR_INVALID_ARG &&
                    lastError().find("already registered") != std::string::npos,
                "duplicate id refused: " + lastError());
    EXPECT_TRUE(ff_pack_replace_stock_json(r.ctx, good.data(), good.size(), "dup-stock") == FF_OK, "replace with the same definition");
    EXPECT_TRUE(ff_pack_remove_stock(r.ctx, "dup-stock") == FF_OK, "remove");
    EXPECT_TRUE(ff_pack_remove_stock(r.ctx, "dup-stock") == FF_ERR_INVALID_ARG, "remove twice");
    EXPECT_TRUE(ff_pack_remove_stock(r.ctx, "vision500t") == FF_ERR_INVALID_ARG, "a pack stock cannot be removed");
    EXPECT_TRUE(ff_pack_stock_is_runtime(r.ctx, "vision500t") == 0 && ff_pack_stock_is_runtime(nullptr, "x") == 0,
                "ff_pack_stock_is_runtime on pack stocks and null");

    // Mutation sweep: every truncation point and byte substitutions of a small valid document
    // either import or fail with a message; none may crash (run this suite under the sanitizers).
    size_t accepted = 0, rejected = 0;
    auto pack = AssetPackView::loadFile(pack_path);
    EXPECT_TRUE(pack.has_value(), "load pack for the mutation sweep");
    if (!pack) return;
    const char subs[] = {'0', '9', '-', '.', 'e', '"', '[', ']', '{', '}', ',', ':', 'x', ' ', '\0', '\xff'};
    uint32_t rng = 12345u;
    auto attempt = [&](const std::string& doc) {
        const auto res = pack->addFilmStockJson(doc, "mutant", true);
        if (res.ok) {
            ++accepted;
            // An accepted mutant must also resolve, push or pull.
            EXPECT_TRUE(pack->resolveFilmStock("mutant", 1.0f).has_value(), "accepted mutant resolves");
        } else {
            ++rejected;
            EXPECT_TRUE(!res.error.empty(), "rejected mutant explains itself");
        }
    };
    for (size_t cut = 0; cut < good.size(); cut += 7) attempt(good.substr(0, cut));
    for (int i = 0; i < 1500; ++i) {
        std::string doc = good;
        rng = rng * 1664525u + 1013904223u;
        const size_t pos = (rng >> 8) % doc.size();
        rng = rng * 1664525u + 1013904223u;
        doc[pos] = subs[(rng >> 8) % sizeof(subs)];
        attempt(doc);
    }
    std::cout << "  mutation sweep: " << accepted << " accepted, " << rejected << " rejected, no crash\n";
}

void testLiveSessions(const std::string& pack_path, const std::string& shader_dir, const fs::path& stocks_dir) {
    std::cout << "--- 4b. Replacing and removing a stock under live still, stream and live-scan sessions ---\n";
    Renderer r;
    EXPECT_TRUE(r.open(pack_path, shader_dir), "open renderer: " + lastError());
    if (!r.ctx) return;
    const std::string defA = readFile(stocks_dir / "example-negative-400.json");
    const std::string defB = readFile(stocks_dir / "portra400.json");
    const char* live = "live-stock";

    // Reference renders of each definition, from their own ids in a separate still session.
    EXPECT_TRUE(ff_pack_add_stock_json(r.ctx, defB.data(), defB.size(), "reference-b") == FF_OK, "register reference B");
    const auto refB = r.render16(Renderer::desc("reference-b", FF_MEDIUM_TRANSMISSION_PRINT, "vision2383", 0.0f));
    const auto refPack = r.render16(Renderer::desc("portra400", FF_MEDIUM_TRANSMISSION_PRINT, "vision2383", 0.0f));
    EXPECT_TRUE(refB && refPack && maxCodeDiff(*refB, *refPack) <= 1, "a stock's id does not change its render");

    // --- Still session ---------------------------------------------------------------------------
    ff_session_still_t still = nullptr;
    EXPECT_TRUE(ff_session_still_create(r.ctx, 512u, &still) == FF_OK, "still session");
    EXPECT_TRUE(ff_pack_add_stock_json(r.ctx, defA.data(), defA.size(), live) == FF_OK, "register A as live-stock");
    const auto g = Renderer::desc(live, FF_MEDIUM_TRANSMISSION_PRINT, "vision2383", 0.0f);
    const auto a1 = r.render16(g, still);
    EXPECT_TRUE(a1.has_value(), "still render with A: " + lastError());
    EXPECT_TRUE(ff_pack_replace_stock_json(r.ctx, defB.data(), defB.size(), live) == FF_OK, "replace live-stock with B");
    const auto b1 = r.render16(g, still);
    EXPECT_TRUE(b1.has_value(), "still render after replace: " + lastError());
    if (a1 && b1 && refB) {
        std::cout << "  still: A vs B differ by up to " << maxCodeDiff(*a1, *b1) << "; after replace vs fresh B: "
                  << maxCodeDiff(*b1, *refB) << "\n";
        EXPECT_TRUE(maxCodeDiff(*a1, *b1) > 1000, "the replaced definition shows");
        EXPECT_TRUE(maxCodeDiff(*b1, *refB) <= 1, "the still session renders the new definition, not a cached one");
    }
    EXPECT_TRUE(ff_pack_remove_stock(r.ctx, live) == FF_OK, "remove live-stock");
    const auto gone = r.render16(g, still);
    std::cout << "  still after removal: " << (gone ? "rendered" : "failed: " + lastError()) << "\n";
    EXPECT_TRUE(!gone.has_value(), "rendering a removed stock fails cleanly");
    EXPECT_TRUE(ff_pack_add_stock_json(r.ctx, defA.data(), defA.size(), live) == FF_OK, "register A again");
    const auto a2 = r.render16(g, still);
    EXPECT_TRUE(a1 && a2 && maxCodeDiff(*a1, *a2) <= 1, "re-registering A renders A again");
    ff_session_still_destroy(still);

    // --- Stream session --------------------------------------------------------------------------
    ff_session_stream_t stream = nullptr, other = nullptr;
    EXPECT_TRUE(ff_session_stream_create(r.ctx, &stream) == FF_OK && ff_session_stream_create(r.ctx, &other) == FF_OK,
                "stream sessions");
    ff_stream_desc_t sd{};
    ff_stream_desc_init_default(&sd);
    sd.stock_id = live;
    sd.medium   = FF_MEDIUM_DIGITAL_OUTPUT;
    sd.enable_grain = 0; // Frame-to-frame grain would hide the comparison below
    ff_stream_desc_t od = sd;
    od.stock_id = "vision500t";
    EXPECT_TRUE(ff_stream_prepare(stream, kW, kH, FF_FMT_RGBA8_UNORM, &sd) == FF_OK, "prepare stream on A: " + lastError());
    EXPECT_TRUE(ff_stream_prepare(other, kW, kH, FF_FMT_RGBA8_UNORM, &od) == FF_OK, "prepare stream on a pack stock");
    EXPECT_TRUE(ff_stream_render(stream, r.input, &sd, r.out8, nullptr) == FF_OK, "stream frame on A");
    EXPECT_TRUE(ff_pack_replace_stock_json(r.ctx, defB.data(), defB.size(), live) == FF_OK, "replace under the stream");
    const ff_status_t stale = ff_stream_render(stream, r.input, &sd, r.out8, nullptr);
    std::cout << "  stream after replace: status " << stale << ": " << lastError() << "\n";
    EXPECT_TRUE(stale == FF_ERR_GPU_FAILURE, "a stream refuses a stock replaced since prepare");
    EXPECT_TRUE(ff_stream_render(other, r.input, &od, r.out8, nullptr) == FF_OK, "a stream on another stock is unaffected");
    EXPECT_TRUE(ff_stream_prepare(stream, kW, kH, FF_FMT_RGBA8_UNORM, &sd) == FF_OK, "re-prepare on B");
    EXPECT_TRUE(ff_stream_render(stream, r.input, &sd, r.out8, nullptr) == FF_OK, "stream frame on B");
    auto read8 = [&]() {
        std::vector<uint8_t> px(static_cast<size_t>(kW) * kH * 4u);
        ff_host_buffer_view_t v{px.data(), kW, kH, kW * 4u, FF_FMT_RGBA8_UNORM, 1};
        EXPECT_TRUE(ff_surface_readback_host(r.ctx, r.out8, &v) == FF_OK, "stream readback");
        return px;
    };
    const auto streamB = read8();
    {
        ff_session_stream_t fresh = nullptr;
        ff_stream_desc_t fd = sd;
        fd.stock_id = "reference-b";
        EXPECT_TRUE(ff_session_stream_create(r.ctx, &fresh) == FF_OK &&
                        ff_stream_prepare(fresh, kW, kH, FF_FMT_RGBA8_UNORM, &fd) == FF_OK &&
                        ff_stream_render(fresh, r.input, &fd, r.out8, nullptr) == FF_OK,
                    "fresh stream on B");
        const auto freshB = read8();
        int d = 0;
        for (size_t i = 0; i < freshB.size(); ++i) d = std::max(d, std::abs(int(freshB[i]) - int(streamB[i])));
        std::cout << "  stream re-prepared on B vs a fresh stream on B: max difference " << d << " of 255\n";
        EXPECT_TRUE(d <= 1, "a re-prepared stream renders the new definition");
        ff_session_stream_destroy(fresh);
    }
    EXPECT_TRUE(ff_pack_remove_stock(r.ctx, live) == FF_OK, "remove under the stream");
    EXPECT_TRUE(ff_stream_render(stream, r.input, &sd, r.out8, nullptr) == FF_ERR_GPU_FAILURE, "a stream refuses a removed stock");
    EXPECT_TRUE(ff_stream_prepare(stream, kW, kH, FF_FMT_RGBA8_UNORM, &sd) != FF_OK, "re-prepare on a removed stock fails");
    EXPECT_TRUE(ff_stream_render(other, r.input, &od, r.out8, nullptr) == FF_OK, "the other stream still renders");
    ff_session_stream_destroy(stream);
    ff_session_stream_destroy(other);

    // --- Live-scan session -----------------------------------------------------------------------
    EXPECT_TRUE(ff_pack_add_stock_json(r.ctx, defA.data(), defA.size(), live) == FF_OK, "register A for live scan");
    ff_session_live_scan_t scan = nullptr;
    EXPECT_TRUE(ff_session_live_scan_create(r.ctx, &scan) == FF_OK, "live scan session");
    ff_graph_desc_t lg = Renderer::desc(live, FF_MEDIUM_DIGITAL_OUTPUT, nullptr, 0.0f);
    lg.producer = FF_PRODUCER_SCAN;
    std::vector<float> scanIn(static_cast<size_t>(kW) * kH * 4u);
    for (size_t i = 0; i < scanIn.size(); ++i) scanIn[i] = (i & 3u) == 3u ? 1.0f : 0.15f + 0.5f * static_cast<float>((i / 4) % kW) / kW;
    std::vector<uint8_t> scanOut(static_cast<size_t>(kW) * kH * 4u);
    ff_host_buffer_view_t src{scanIn.data(), kW, kH, kW * 16u, FF_FMT_RGBA32_FLOAT, 0};
    ff_host_buffer_view_t dst{scanOut.data(), kW, kH, kW * 4u, FF_FMT_RGBA8_UNORM, 1};
    EXPECT_TRUE(ff_live_scan_prepare(scan, kW, kH, FF_FMT_RGBA32_FLOAT, FF_FMT_RGBA8_UNORM, &lg) == FF_OK,
                "live scan prepare on A: " + lastError());
    EXPECT_TRUE(ff_live_scan_render_host(scan, &src, &lg, 0.0f, &dst, nullptr) == FF_OK, "live scan frame on A: " + lastError());
    EXPECT_TRUE(ff_pack_replace_stock_json(r.ctx, defB.data(), defB.size(), live) == FF_OK, "replace under the live scan");
    const ff_status_t scanStale = ff_live_scan_render_host(scan, &src, &lg, 0.0f, &dst, nullptr);
    std::cout << "  live scan after replace: status " << scanStale << ": " << lastError() << "\n";
    EXPECT_TRUE(scanStale != FF_OK, "a live scan refuses a stock replaced since prepare");
    EXPECT_TRUE(ff_live_scan_prepare(scan, kW, kH, FF_FMT_RGBA32_FLOAT, FF_FMT_RGBA8_UNORM, &lg) == FF_OK, "live scan re-prepare on B");
    EXPECT_TRUE(ff_live_scan_render_host(scan, &src, &lg, 0.0f, &dst, nullptr) == FF_OK, "live scan frame on B");
    ff_session_live_scan_destroy(scan);

    // --- Registration before any pack is mounted -------------------------------------------------
    {
        ff_context_desc_t cd{};
        cd.backend             = test_gpu_backend(shader_dir.c_str());
        cd.compiled_shader_dir = shader_dir.c_str();
        ff_context_t bare = nullptr;
        EXPECT_TRUE(ff_context_create(&cd, &bare) == FF_OK, "context without a pack");
        EXPECT_TRUE(ff_pack_add_stock_json(bare, defA.data(), defA.size(), "early-stock") == FF_OK,
                    "register before mounting: " + lastError());
        EXPECT_TRUE(ff_pack_stock_is_runtime(bare, "early-stock") == 1, "registered before mounting");
        EXPECT_TRUE(ff_pack_mount_file(bare, pack_path.c_str()) == FF_OK, "mount after registering");
        EXPECT_TRUE(ff_pack_has_stock(bare, "early-stock") == 1, "early registration visible once mounted");
        ff_context_destroy(bare);
    }

    // --- Remount: registered stocks belong to the context ----------------------------------------
    EXPECT_TRUE(ff_pack_mount_file(r.ctx, pack_path.c_str()) == FF_OK, "remount the pack");
    EXPECT_TRUE(ff_pack_has_stock(r.ctx, live) == 1 && ff_pack_stock_is_runtime(r.ctx, live) == 1,
                "a registered stock survives a remount");
}

} // namespace

int main(int argc, char** argv) {
    if (argc < 5) {
        std::cerr << "usage: test_runtime_stocks <full_catalog.ffpack> <metal shader dir> <stock json dir> <custom fixture dir>\n";
        return 2;
    }
    const std::string pack = argv[1], shaders = argv[2];
    const fs::path stocks = argv[3], fixtures = argv[4];

    testCatalogueFieldParity(pack, stocks);
    testRenderParity(pack, shaders, stocks);
    testCustomFilms(pack, shaders, fixtures);
    testMalformedDocuments(pack, shaders, stocks);
    testLiveSessions(pack, shaders, stocks);

    if (g_failures) {
        std::cerr << "test_runtime_stocks: " << g_failures << " failure(s)\n";
        return 1;
    }
    std::cout << "test_runtime_stocks: all checks passed\n";
    return 0;
}
