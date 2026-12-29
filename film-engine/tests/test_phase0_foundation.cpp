#include "film/assets/pack_loader.hpp"
#include "film/assets/spectral.hpp"
#include "film/assets/status_unmix.hpp"
#include "film/core/types.hpp"
#include "film/graph/gpu_params.hpp"
#include "film/oracle/film_test_oracle.hpp"
#include "golden_shipping_fotufilm.hpp"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <fstream>
#include <iostream>
#include <limits>
#include <string>
#include <vector>

namespace {

using namespace film::core;
using namespace film::assets;
using namespace film::oracle;
using namespace film::tests::goldens;

int g_failures = 0;

#define EXPECT_TRUE(cond, msg)                                                           \
    do {                                                                                 \
        if (!(cond)) {                                                                   \
            std::cerr << "[FAIL] " << __FILE__ << ":" << __LINE__ << " (" << (msg)       \
                      << "): condition `" #cond "` failed\n";                            \
            ++g_failures;                                                                \
        }                                                                                \
    } while (0)

#define EXPECT_NEAR(a, b, tol, msg)                                                      \
    do {                                                                                 \
        double _va = static_cast<double>(a);                                             \
        double _vb = static_cast<double>(b);                                             \
        double _err = std::abs(_va - _vb);                                               \
        if (!(_err <= (tol))) {                                                          \
            std::cerr << "[FAIL] " << __FILE__ << ":" << __LINE__ << " (" << (msg)       \
                      << "): |" << _va << " - " << _vb << "| = " << _err                 \
                      << " > tol " << (tol) << "\n";                                     \
            ++g_failures;                                                                \
        }                                                                                \
    } while (0)

// Exact linear Display P3 conversion for comparing against 16-bit Display P3 TIFF shipping goldens
std::array<double, 3> xyzToDisplayP3(const std::array<double, 3>& xyz) noexcept {
    return {
         2.493496911941426 * xyz[0] - 0.931383617919124 * xyz[1] - 0.402710784450717 * xyz[2],
        -0.829488969561575 * xyz[0] + 1.762664060318346 * xyz[1] + 0.023624685841944 * xyz[2],
         0.035845830243784 * xyz[0] - 0.076172389268042 * xyz[1] + 0.956884524007687 * xyz[2]
    };
}
std::array<double, 3> displayP3ToXYZ(const std::array<double, 3>& p3) noexcept {
    return {
        0.486570948648216 * p3[0] + 0.265667693169093 * p3[1] + 0.198217285234362 * p3[2],
        0.228974564069749 * p3[0] + 0.691738521836506 * p3[1] + 0.079286914093745 * p3[2],
        0.000000000000000 * p3[0] + 0.045113381858903 * p3[1] + 1.043944368900976 * p3[2]
    };
}

// Helper to build minimal synthetic FlatBuffers AssetPack in memory for value-level security tests
struct MalformedPackOptions {
    uint32_t schema_version       = 1;
    bool     unsorted_keys        = false;
    bool     duplicate_ids        = false;
    bool     inject_nan           = false;
    float    dye_peak             = 1.0f;
    int      sensitivity_count    = 3;
    bool     unreachable_status_m = false;
    bool     positive_polarity    = false;
    float    callier_q0           = 1.0f;
    float    curve_dmax           = 2.0f;
    bool     extreme_neg_dye      = false;
    float    curve_dmin           = 0.0f;
    float    base_density         = 0.0f;
    float    ref_kelvin           = 5500.0f;
    bool     embedded_nul_id      = false;
    bool     embedded_nul_ref     = false;
    bool     mono_with_3dye       = false;
    float    mtf_sigma_mm         = 0.0f;
};

std::vector<uint8_t> buildSyntheticPackBuffer(const MalformedPackOptions& opt) {
    flatbuffers::FlatBufferBuilder fbb(4096);

    auto makeSampled = [&](const std::vector<float>& vals) {
        auto v = fbb.CreateVector(vals);
        auto ss = CreateSampledSpec(fbb, 380.0f, 5.0f, v);
        return CreateSpectralCurve(fbb, SpectralSource::SampledSpec, ss.Union());
    };
    auto makeGauss = [&](float center, float fwhm, float peak) {
        auto gs = CreateGaussianSpec(fbb, center, fwhm, peak);
        return CreateSpectralCurve(fbb, SpectralSource::GaussianSpec, gs.Union());
    };

    std::vector<float> zero81(81, opt.base_density);
    if (opt.inject_nan) zero81[10] = std::numeric_limits<float>::quiet_NaN();

    // DyeSets
    auto makeDyeSet = [&](const char* id, size_t id_len = 0) {
        std::vector<float> d0(81, 0.0f);
        for (int i = 0; i < 81; ++i) d0[i] = opt.dye_peak * std::exp(-0.5f * std::pow((380.0f + 5.0f * i - 650.0f) / 34.0f, 2.0f));
        if (opt.extreme_neg_dye) d0[0] = -3.4e38f;
        std::vector<flatbuffers::Offset<SpectralCurve>> dyes = {
            makeSampled(d0),
            makeGauss(545.0f, 75.0f, opt.dye_peak),
            makeGauss(445.0f, 70.0f, opt.dye_peak),
        };
        std::vector<float> cq = {opt.callier_q0, 1.0f, 1.0f};
        auto idStr = id_len ? fbb.CreateString(id, id_len) : fbb.CreateString(id);
        return CreateDyeSet(fbb, idStr,
                            opt.positive_polarity ? Polarity::Positive : Polarity::Negative,
                            fbb.CreateVector(dyes), 0, 0, fbb.CreateVector(cq));
    };

    std::vector<flatbuffers::Offset<DyeSet>> dyeSets;
    if (opt.unsorted_keys) {
        dyeSets.push_back(makeDyeSet("dyes_z"));
        dyeSets.push_back(makeDyeSet("dyes_a"));
    } else if (opt.duplicate_ids) {
        dyeSets.push_back(makeDyeSet("dyes_a"));
        dyeSets.push_back(makeDyeSet("dyes_a"));
    } else if (opt.embedded_nul_id) {
        const char badId[8] = {'d','y','e','s','_','a','\0','x'};
        dyeSets.push_back(makeDyeSet(badId, 8));
    } else {
        dyeSets.push_back(makeDyeSet("dyes_a"));
    }

    auto bs = CreateBaseSupport(fbb, fbb.CreateString("base_a"), makeSampled(zero81));
    std::vector<flatbuffers::Offset<BaseSupport>> bases = {bs};

    std::vector<flatbuffers::Offset<SpectralCurve>> sens;
    for (int i = 0; i < opt.sensitivity_count; ++i) {
        sens.push_back(makeGauss(640.0f - 100.0f * static_cast<float>(i), 50.0f, 1.0f));
    }

    auto makeCurve = [&](LayerKind layer, float d0, float d1, DensityBasis basis) {
        std::vector<flatbuffers::Offset<CurvePoint>> pts = {
            CreateCurvePoint(fbb, -2.0f, d0),
            CreateCurvePoint(fbb,  0.0f, 0.5f * (d0 + d1)),
            CreateCurvePoint(fbb,  2.0f, d1),
        };
        return CreateCharacteristicCurve(fbb, layer, basis, fbb.CreateVector(pts));
    };

    DensityBasis basis = opt.unreachable_status_m ? DensityBasis::StatusM : DensityBasis::AnalyticalNet;
    std::vector<flatbuffers::Offset<CharacteristicCurve>> curves;
    if (opt.unreachable_status_m) {
        // Physically impossible negative Red Status M density alongside positive G/B (> 0.2 D residual!)
        curves.push_back(makeCurve(LayerKind::Red,   -0.5f, -0.4f, basis));
        curves.push_back(makeCurve(LayerKind::Green,  0.1f,  1.5f, basis));
        curves.push_back(makeCurve(LayerKind::Blue,   0.1f,  1.5f, basis));
    } else if (opt.mono_with_3dye) {
        curves.push_back(makeCurve(LayerKind::Mono,   0.0f, opt.curve_dmax, basis));
    } else {
        curves.push_back(makeCurve(LayerKind::Red,   opt.curve_dmin, opt.curve_dmax, basis));
        curves.push_back(makeCurve(LayerKind::Green, opt.curve_dmin, opt.curve_dmax, basis));
        curves.push_back(makeCurve(LayerKind::Blue,  opt.curve_dmin, opt.curve_dmax, basis));
    }

    auto cond = CreateDevelopmentCondition(fbb, 0.0f, fbb.CreateVector(curves));
    std::vector<flatbuffers::Offset<DevelopmentCondition>> conds = {cond};
    auto sn = CreateSensitometry(fbb, fbb.CreateString("sens_a"), 100.0f, opt.ref_kelvin,
                                 fbb.CreateVector(sens), fbb.CreateVector(conds));
    std::vector<flatbuffers::Offset<Sensitometry>> sensVec = {sn};

    std::vector<flatbuffers::Offset<OpticalStack>> opticsVec;
    flatbuffers::Offset<flatbuffers::String> opticsRef = 0;
    if (opt.mtf_sigma_mm > 0.0f) {
        std::vector<float> sigmas = {opt.mtf_sigma_mm, opt.mtf_sigma_mm, opt.mtf_sigma_mm};
        auto op = CreateOpticalStack(fbb, fbb.CreateString("opt_a"), 0, fbb.CreateVector(sigmas));
        opticsVec.push_back(op);
        opticsRef = fbb.CreateString("opt_a");
    }

    auto baseRef = opt.embedded_nul_ref
        ? fbb.CreateString("base_a\0x", 8)
        : fbb.CreateString("base_a");
    auto fs = CreateFilmStockRecipe(fbb, fbb.CreateString("stock_a"), fbb.CreateString("Stock A"),
                                    fbb.CreateString("dyes_a"), baseRef,
                                    opticsRef, fbb.CreateString("sens_a"), 0, 36.0f, 24.0f);
    std::vector<flatbuffers::Offset<FilmStockRecipe>> stocks = {fs};

    auto pack = CreateAssetPack(fbb, opt.schema_version,
                                fbb.CreateVector(dyeSets),
                                fbb.CreateVector(bases),
                                opticsVec.empty() ? 0 : fbb.CreateVector(opticsVec),
                                fbb.CreateVector(sensVec),
                                0,
                                fbb.CreateVector(stocks),
                                0, 0);
    FinishAssetPackBuffer(fbb, pack);
    return std::vector<uint8_t>(fbb.GetBufferPointer(), fbb.GetBufferPointer() + fbb.GetSize());
}

void testDensityEncodingAndNaNSafety() {
    std::cout << "--- Test 1: Exact-Zero RGBA16Uint DensityEncoding & NaN/Inf Safety ---\n";
    DensityEncoding enc{};
    EXPECT_TRUE(enc.zero_code == 4369, "exact zero code 65535/15 == 4369");
    uint16_t uZero = enc.packUint16(0.0f);
    EXPECT_TRUE(uZero == 4369u, "packUint16(0.0f) == 4369");
    float unpackedZero = enc.unpackUint16(uZero);
    EXPECT_TRUE(unpackedZero == 0.0f && !std::signbit(unpackedZero), "unpackUint16(4369) == +0.0f");

    // NaN and Inf safety (no UB!)
    const float qnan = std::numeric_limits<float>::quiet_NaN();
    const float pinf = std::numeric_limits<float>::infinity();
    EXPECT_TRUE(enc.packUint16(qnan) == 4369u, "packUint16(NaN) safely maps to zero_code");
    EXPECT_TRUE(enc.packUint16(-pinf) == 0u, "packUint16(-inf) safely clamps to 0");
    EXPECT_TRUE(enc.packUint16(+pinf) == 65535u, "packUint16(+inf) safely clamps to 65535");

    SampledCurve1D c{{-2.0f, 0.0f, 2.0f}, {0.1f, 0.8f, 2.1f}};
    float evalNan = c.evaluate(qnan);
    EXPECT_TRUE(std::isfinite(evalNan) && evalNan == 0.0f, "SampledCurve1D::evaluate(NaN) safe without OOB");

    std::array<float, 4> vals = {0.1f, 0.5f, qnan, 0.9f};
    auto rNanStep = resampleSpectrum81(380.0f, qnan, vals);
    auto rNanStart = resampleSpectrum81(qnan, 5.0f, vals);
    auto rNanVal = resampleSpectrum81(380.0f, 100.0f, vals);
    for (float v : rNanStep)  EXPECT_TRUE(std::isfinite(v) && v == 0.0f, "resampleSpectrum81(NaN step) safe");
    for (float v : rNanStart) EXPECT_TRUE(std::isfinite(v) && v == 0.0f, "resampleSpectrum81(NaN start) safe");
    for (float v : rNanVal)   EXPECT_TRUE(std::isfinite(v), "resampleSpectrum81(NaN value) produces finite values");
    auto pExtremeK = planckianIlluminantNorm(1e30f);
    for (float v : pExtremeK) EXPECT_TRUE(std::isfinite(v) && v >= 0.0f, "planckianIlluminantNorm(1e30 K) clamped finite");

    double maxErr = 0.0;
    for (int i = 0; i <= 10000; ++i) {
        float d = enc.bias_d + enc.span_d * (static_cast<float>(i) / 10000.0f);
        float rt = enc.unpackUint16(enc.packUint16(d));
        maxErr = std::max(maxErr, std::abs(static_cast<double>(rt) - static_cast<double>(d)));
    }
    const double halfStep = 0.5 * (static_cast<double>(enc.span_d) / 65535.0);
    EXPECT_TRUE(maxErr <= halfStep + 1e-6, "round-trip quantization error <= 0.5 LSB");
    EXPECT_TRUE(enc.packUint16(-1.0f) == 0u, "lower clamp == 0");
    EXPECT_TRUE(enc.packUint16(10.0f) == 65535u, "upper clamp == 65535");
    std::cout << "  [PASS] pack(0.0)=4369 -> +0.0f exact, NaN/Inf paths safe, maxRoundTripErr=" << maxErr << " D\n";
}

void testPackVerificationAndSecurity(const std::string& packPath, std::vector<uint8_t>& outBytes) {
    std::cout << "--- Test 2: Zero-Copy AssetPackView Verification & Value-Level Security ---\n";
    // Baseline synthetic pack MUST mount cleanly
    auto validSynth = buildSyntheticPackBuffer({});
    auto vBase = AssetPackView::mountBuffer(validSynth);
    EXPECT_TRUE(vBase.has_value(), "valid baseline synthetic pack mounts");

    // Content hash sensitivity: polarity, callier_q, nominal_dmax MUST produce distinct content_hash!
    auto sBase = vBase ? vBase->resolveFilmStock("stock_a") : std::nullopt;
    auto pPol  = buildSyntheticPackBuffer({.positive_polarity = true});
    auto pCal  = buildSyntheticPackBuffer({.callier_q0 = 1.42f});
    auto pDmax = buildSyntheticPackBuffer({.curve_dmax = 3.1f});
    auto sPol  = AssetPackView::mountBuffer(pPol)->resolveFilmStock("stock_a");
    auto sCal  = AssetPackView::mountBuffer(pCal)->resolveFilmStock("stock_a");
    auto sDmax = AssetPackView::mountBuffer(pDmax)->resolveFilmStock("stock_a");
    EXPECT_TRUE(sBase && sPol && sCal && sDmax, "hash-variant packs resolve");
    if (sBase && sPol && sCal && sDmax) {
        uint64_t h0 = sBase->material->content_hash;
        EXPECT_TRUE(h0 != sPol->material->content_hash,  "content_hash includes polarity");
        EXPECT_TRUE(h0 != sCal->material->content_hash,  "content_hash includes callier_q");
        EXPECT_TRUE(h0 != sDmax->material->content_hash, "content_hash includes nominal_dmax");
    }

    // All malformed value-level cases MUST be rejected by mountBuffer!
    EXPECT_TRUE(!AssetPackView::mountBuffer(buildSyntheticPackBuffer({.unsorted_keys = true})).has_value(),
                "reject unsorted keys");
    EXPECT_TRUE(!AssetPackView::mountBuffer(buildSyntheticPackBuffer({.duplicate_ids = true})).has_value(),
                "reject duplicate ids");
    EXPECT_TRUE(!AssetPackView::mountBuffer(buildSyntheticPackBuffer({.schema_version = 999})).has_value(),
                "reject unsupported schema_version 999");
    EXPECT_TRUE(!AssetPackView::mountBuffer(buildSyntheticPackBuffer({.inject_nan = true})).has_value(),
                "reject NaN values");
    EXPECT_TRUE(!AssetPackView::mountBuffer(buildSyntheticPackBuffer({.dye_peak = 0.5f})).has_value(),
                "reject non-unit (half-peak) dyes");
    EXPECT_TRUE(!AssetPackView::mountBuffer(buildSyntheticPackBuffer({.sensitivity_count = 2})).has_value(),
                "reject invalid 2-channel spectral_sensitivities");
    EXPECT_TRUE(!AssetPackView::mountBuffer(buildSyntheticPackBuffer({.unreachable_status_m = true})).has_value(),
                "reject unreachable Status M curve (residual > 1e-3 D)");
    EXPECT_TRUE(!AssetPackView::mountBuffer(buildSyntheticPackBuffer({.extreme_neg_dye = true})).has_value(),
                "reject extreme negative dye value (-3.4e38)");
    EXPECT_TRUE(!AssetPackView::mountBuffer(buildSyntheticPackBuffer({.curve_dmin = -400.0f})).has_value(),
                "reject absurd negative curve density (-400 D)");
    EXPECT_TRUE(!AssetPackView::mountBuffer(buildSyntheticPackBuffer({.base_density = -40.0f})).has_value(),
                "reject absurd negative base density (-40 D)");
    EXPECT_TRUE(!AssetPackView::mountBuffer(buildSyntheticPackBuffer({.ref_kelvin = 1e25f})).has_value(),
                "reject extreme Planckian kelvin (1e25 K)");
    EXPECT_TRUE(!AssetPackView::mountBuffer(buildSyntheticPackBuffer({.embedded_nul_id = true})).has_value(),
                "reject ID containing embedded NUL byte");
    EXPECT_TRUE(!AssetPackView::mountBuffer(buildSyntheticPackBuffer({.embedded_nul_ref = true})).has_value(),
                "reject ref field containing embedded NUL byte");
    EXPECT_TRUE(!AssetPackView::mountBuffer(buildSyntheticPackBuffer({.mtf_sigma_mm = 1e30f})).has_value(),
                "reject absurd mtf_sigma_mm = 1e30");
    EXPECT_TRUE(!AssetPackView::mountBuffer(buildSyntheticPackBuffer({.sensitivity_count = 1, .mono_with_3dye = true})).has_value(),
                "reject mono recipe pointing at 3-dye color DyeSet");

    // Structural corrupt / truncated buffer rejections
    std::vector<uint8_t> empty;
    EXPECT_TRUE(!AssetPackView::mountBuffer(empty).has_value(), "reject empty buffer");
    std::vector<uint8_t> badMagic = {'B', 'A', 'D', '!', 'X', 'X', 'X', 'X', 0, 0, 0, 0};
    EXPECT_TRUE(!AssetPackView::mountBuffer(badMagic).has_value(), "reject wrong magic");

    std::ifstream f(packPath, std::ios::binary | std::ios::ate);
    EXPECT_TRUE(f.good(), "open test_open_pack.ffpack");
    if (!f.good()) return;
    size_t sz = static_cast<size_t>(f.tellg());
    outBytes.resize(sz);
    f.seekg(0, std::ios::beg);
    f.read(reinterpret_cast<char*>(outBytes.data()), static_cast<std::streamsize>(sz));

    std::span<const uint8_t> truncated(outBytes.data(), outBytes.size() / 2);
    EXPECT_TRUE(!AssetPackView::mountBuffer(truncated).has_value(), "reject truncated pack");
    std::vector<uint8_t> corrupted = outBytes;
    corrupted[0] = 0xFF; corrupted[1] = 0xFF; corrupted[2] = 0xFF; corrupted[3] = 0x7F;
    EXPECT_TRUE(!AssetPackView::mountBuffer(corrupted).has_value(), "reject corrupted root offset");

    auto view = AssetPackView::mountBuffer(outBytes);
    EXPECT_TRUE(view.has_value(), "mount valid .ffpack zero-copy");
    if (!view) return;
    EXPECT_TRUE(view->schemaVersion() == 1u, "schema_version == 1");
    EXPECT_TRUE(!view->resolveFilmStock("nonexistent_stock").has_value(), "missing stock -> nullopt");

    auto v500  = view->resolveFilmStock("vision500t");
    auto hp5   = view->resolveFilmStock("hp5plus400");
    auto prov  = view->resolveFilmStock("provia100f");
    auto v2383 = view->resolveTransmissionPrint("vision2383");
    EXPECT_TRUE(v500 && hp5 && prov && v2383, "resolve all open stocks and Vision 2383");
    if (!v500 || !hp5 || !prov || !v2383) return;

    EXPECT_TRUE(v500->material->layout == DensityLayout::ColorCMY_Silver, "vision500t has 4-ch CMY+Silver");
    EXPECT_TRUE(hp5->material->layout == DensityLayout::MonoSilver, "hp5plus400 is MonoSilver");
    EXPECT_TRUE(prov->material->polarity == FilmPolarity::Positive, "provia100f is Positive");

    // Verify Vision 2383 nominal_midgrey_d matches LAD Status A aim (net Status A for 3D Status-A print stocks!)
    EXPECT_TRUE(v2383->has_lad_aim, "vision2383 has nominal LAD aim");
    EXPECT_TRUE(v2383->curves_are_status_a, "vision2383 retains raw Status A curves for exact 3D unmixing");
    std::array<Spectrum81, 3> dyes2383 = {
        v2383->material->unit_dyes[0], v2383->material->unit_dyes[1], v2383->material->unit_dyes[2]
    };
    auto sa2383 = BaseAwareDyeUnmixer::forBasis(dyes2383, v2383->material->base_mask_spectrum, IntegralBasis::StatusA);
    auto ladUnmixed = sa2383.unmixNetDensity({
        v2383->material->nominal_midgrey_d[0],
        v2383->material->nominal_midgrey_d[1],
        v2383->material->nominal_midgrey_d[2]
    }, false).analytical_net_d;
    auto ladRoundTrip = sa2383.forwardNetDensity(ladUnmixed);
    EXPECT_NEAR(ladRoundTrip[0], v2383->material->nominal_midgrey_d[0], 1e-4, "2383 LAD Status A 3D roundtrip R");
    EXPECT_NEAR(ladRoundTrip[1], v2383->material->nominal_midgrey_d[1], 1e-4, "2383 LAD Status A 3D roundtrip G");
    EXPECT_NEAR(ladRoundTrip[2], v2383->material->nominal_midgrey_d[2], 1e-4, "2383 LAD Status A 3D roundtrip B");
    EXPECT_NEAR(v2383->nominal_lad_status_a[0], 1.09, 1e-4, "2383 gross Status A aim R == 1.09");
    EXPECT_NEAR(v2383->nominal_lad_status_a[1], 1.06, 1e-4, "2383 gross Status A aim G == 1.06");
    EXPECT_NEAR(v2383->nominal_lad_status_a[2], 1.03, 1e-4, "2383 gross Status A aim B == 1.03");

    float minMagenta = *std::min_element(v500->material->unit_dyes[1].begin(), v500->material->unit_dyes[1].end());
    EXPECT_TRUE(minMagenta < 0.0f, "vision500t preserves signed negative coupler-depletion lobe in Magenta");

    // Verify every mounted stock, transmission print (including exact LAD Status A aim!), and reflection paper resolves cleanly
    auto stockIds = view->listFilmStockIds();
    auto printIds = view->listTransmissionPrintIds();
    auto paperIds = view->listReflectionPaperIds();
    EXPECT_TRUE(stockIds.size() >= 4u, "mounted pack contains core film stocks");
    EXPECT_TRUE(printIds.size() >= 1u, "mounted pack contains at least 1 transmission print");
    EXPECT_TRUE(paperIds.size() >= 2u, "mounted pack contains at least 2 reflection papers");
    for (const auto& sid : stockIds) {
        auto st = view->resolveFilmStock(sid);
        EXPECT_TRUE(st.has_value() && st->material != nullptr, "every listed stock resolves cleanly");
    }
    for (const auto& pid : printIds) {
        auto tp = view->resolveTransmissionPrint(pid);
        EXPECT_TRUE(tp.has_value() && tp->material != nullptr, "every listed transmission print resolves cleanly");
        if (tp && tp->has_lad_aim) {
            std::array<Spectrum81, 3> pDyes = {
                tp->material->unit_dyes[0], tp->material->unit_dyes[1], tp->material->unit_dyes[2]
            };
            auto saP = BaseAwareDyeUnmixer::forBasis(pDyes, tp->material->base_mask_spectrum, IntegralBasis::StatusA);
            if (tp->curves_are_status_a) {
                auto unm = saP.unmixNetDensity({
                    tp->material->nominal_midgrey_d[0],
                    tp->material->nominal_midgrey_d[1],
                    tp->material->nominal_midgrey_d[2]
                }, false).analytical_net_d;
                auto rt = saP.forwardNetDensity(unm);
                EXPECT_NEAR(rt[0], tp->material->nominal_midgrey_d[0], 1e-4, "transmission print 3D Status A LAD R roundtrip");
                EXPECT_NEAR(rt[1], tp->material->nominal_midgrey_d[1], 1e-4, "transmission print 3D Status A LAD G roundtrip");
                EXPECT_NEAR(rt[2], tp->material->nominal_midgrey_d[2], 1e-4, "transmission print 3D Status A LAD B roundtrip");
            } else {
                auto ladP = saP.forwardGrossDensity({
                    tp->material->nominal_midgrey_d[0],
                    tp->material->nominal_midgrey_d[1],
                    tp->material->nominal_midgrey_d[2]
                });
                EXPECT_NEAR(ladP[0], tp->nominal_lad_status_a[0], 1e-4, "transmission print LAD Status A R matches aim");
                EXPECT_NEAR(ladP[1], tp->nominal_lad_status_a[1], 1e-4, "transmission print LAD Status A G matches aim");
                EXPECT_NEAR(ladP[2], tp->nominal_lad_status_a[2], 1e-4, "transmission print LAD Status A B matches aim");
            }
        }
    }
    for (const auto& rid : paperIds) {
        auto rp = view->resolveReflectionPaper(rid);
        EXPECT_TRUE(rp.has_value() && !rp->components.empty(), "every listed reflection paper resolves cleanly");
    }

    std::cout << "  [PASS] Mounted " << outBytes.size() << " B (" << stockIds.size() << " stocks, "
              << printIds.size() << " prints, " << paperIds.size() << " papers); rejected all 19 malformed/corrupt packs; "
              << "2383 LAD=(" << v2383->material->nominal_midgrey_d[0] << ","
              << v2383->material->nominal_midgrey_d[1] << "," << v2383->material->nominal_midgrey_d[2] << ")\n";
}

void testBaseAwareUnmixingAndHuntTable(const AssetPackView& pack) {
    std::cout << "--- Test 3: Hunt Table 14.1 ISO 5-3 Status M/A/Visual & Base-Aware Unmixing ---\n";
    // Independent verification of Hunt 6th ed. Table 14.1 ISO 5-3 Status M (peaks 640 / 540 / 450 nm)
    const auto& smW = isoStatusMWeights();
    auto peakWl = [](const Spectrum81& s) {
        size_t idx = static_cast<size_t>(std::distance(s.begin(), std::max_element(s.begin(), s.end())));
        return kSpectralMinNm + static_cast<float>(idx) * kSpectralStepNm;
    };
    EXPECT_NEAR(peakWl(smW[0]), 640.0, 0.1, "ISO 5-3 Status M Red peaks at 640 nm");
    EXPECT_NEAR(peakWl(smW[1]), 540.0, 0.1, "ISO 5-3 Status M Green peaks at 540 nm");
    EXPECT_NEAR(peakWl(smW[2]), 450.0, 0.1, "ISO 5-3 Status M Blue peaks at 450 nm");
    // Exact Hunt Table 14.1 non-Gaussian log10 ratios relative to peak (5.000):
    //   P_MR(620) = 2.109 -> 10^(2.109-5.000) = 1.2853e-3, P_MR(700) = 3.099 -> 1.2560e-2
    //   P_MG(500) = 3.804 -> 6.3680e-2, P_MG(590) = 3.172 -> 1.4859e-2
    //   P_MB(420) = 4.111 -> 1.2912e-1, P_MB(500) = 2.990 -> 9.7724e-3
    EXPECT_NEAR(smW[0][(620 - 380) / 5] / smW[0][(640 - 380) / 5], std::pow(10.0, 2.109 - 5.0), 1e-6, "Hunt P_MR(620/640)");
    EXPECT_NEAR(smW[0][(700 - 380) / 5] / smW[0][(640 - 380) / 5], std::pow(10.0, 3.099 - 5.0), 1e-6, "Hunt P_MR(700/640)");
    EXPECT_NEAR(smW[1][(500 - 380) / 5] / smW[1][(540 - 380) / 5], std::pow(10.0, 3.804 - 5.0), 1e-6, "Hunt P_MG(500/540)");
    EXPECT_NEAR(smW[1][(590 - 380) / 5] / smW[1][(540 - 380) / 5], std::pow(10.0, 3.172 - 5.0), 1e-6, "Hunt P_MG(590/540)");
    EXPECT_NEAR(smW[2][(420 - 380) / 5] / smW[2][(450 - 380) / 5], std::pow(10.0, 4.111 - 5.0), 1e-6, "Hunt P_MB(420/450)");
    EXPECT_NEAR(smW[2][(500 - 380) / 5] / smW[2][(450 - 380) / 5], std::pow(10.0, 2.990 - 5.0), 1e-6, "Hunt P_MB(500/450)");

    // ISO 5-3 visual diffuse weighting (S_H * yBar) must be warmer than D65 * yBar (higher red/blue ratio!)
    const auto& visW = visualDiffuseWeights();
    double ratioSH  = visW[(600 - 380) / 5] / visW[(480 - 380) / 5];
    double ratioD65 = (illuminantD65Norm()[(600 - 380) / 5] * cieYBar()[(600 - 380) / 5]) /
                      (illuminantD65Norm()[(480 - 380) / 5] * cieYBar()[(480 - 380) / 5]);
    EXPECT_TRUE(ratioSH > ratioD65 * 2.0, "ISO 5-3 visual diffuse uses warm S_H influx spectrum, not D65");

    auto v500   = pack.resolveFilmStock("vision500t");
    auto v500sm = pack.resolveFilmStock("vision500t_statusm");
    auto v2383  = pack.resolveTransmissionPrint("vision2383");
    auto hp5    = pack.resolveFilmStock("hp5plus400");
    EXPECT_TRUE(v500 && v500sm && v2383 && hp5, "stocks loaded for unmix tests");
    if (!v500 || !v500sm || !v2383 || !hp5) return;

    std::array<Spectrum81, 3> dyes500 = {
        v500->material->unit_dyes[0], v500->material->unit_dyes[1], v500->material->unit_dyes[2]
    };
    auto smUnmix = BaseAwareDyeUnmixer::forBasis(dyes500, v500->material->base_mask_spectrum, IntegralBasis::StatusM);
    double maxSmErr = 0.0;
    const double levels[3] = {0.0, 0.85, 2.25};
    for (double d0 : levels) {
        for (double d1 : levels) {
            for (double d2 : levels) {
                auto netM = smUnmix.forwardNetDensity({d0, d1, d2});
                auto rec  = smUnmix.unmixNetDensity(netM, false);
                maxSmErr = std::max(maxSmErr, std::abs(rec.analytical_net_d[0] - d0));
                maxSmErr = std::max(maxSmErr, std::abs(rec.analytical_net_d[1] - d1));
                maxSmErr = std::max(maxSmErr, std::abs(rec.analytical_net_d[2] - d2));
            }
        }
    }
    EXPECT_TRUE(maxSmErr < 1e-8, "ISO 5-3 Status M base-aware round-trip < 1e-8 D");

    auto clamped = smUnmix.unmixNetDensity({-0.20, 0.90, 0.40}, false);
    EXPECT_TRUE(clamped.analytical_net_d[0] == 0.0 && clamped.analytical_net_d[1] >= 0.0 && clamped.analytical_net_d[2] >= 0.0,
                "active-set keeps d >= 0 and pins negative channel");

    std::array<Spectrum81, 3> dyes2383 = {
        v2383->material->unit_dyes[0], v2383->material->unit_dyes[1], v2383->material->unit_dyes[2]
    };
    auto saUnmix = BaseAwareDyeUnmixer::forBasis(dyes2383, v2383->material->base_mask_spectrum, IntegralBasis::StatusA);
    double maxSaErr = 0.0;
    for (double d0 : levels) {
        for (double d1 : levels) {
            for (double d2 : levels) {
                auto netA = saUnmix.forwardNetDensity({d0, d1, d2});
                auto rec  = saUnmix.unmixNetDensity(netA, false);
                maxSaErr = std::max(maxSaErr, std::abs(rec.analytical_net_d[0] - d0));
                maxSaErr = std::max(maxSaErr, std::abs(rec.analytical_net_d[1] - d1));
                maxSaErr = std::max(maxSaErr, std::abs(rec.analytical_net_d[2] - d2));
            }
        }
    }
    EXPECT_TRUE(maxSaErr < 1e-8, "Status A base-aware round-trip < 1e-8 D");

    double maxMonoErr = 0.0;
    auto evalVisualNet = [&](double d) {
        double s0 = 0.0, sd = 0.0;
        for (size_t i = 0; i < kSpectralBands; ++i) {
            double b = hp5->material->base_mask_spectrum[i];
            double e = hp5->material->unit_dyes[0][i];
            s0 += visW[i] * std::exp(-b * kLn10);
            sd += visW[i] * std::exp(-(b + d * e) * kLn10);
        }
        return -std::log10(sd) - (-std::log10(s0));
    };
    for (double d : {0.0, 0.4, 1.2, 2.5}) {
        double rec = unmixMonoVisualDensity(hp5->material->unit_dyes[0], hp5->material->base_mask_spectrum, evalVisualNet(d));
        maxMonoErr = std::max(maxMonoErr, std::abs(rec - d));
    }
    EXPECT_TRUE(maxMonoErr < 1e-8, "Mono VisualDiffuse base-aware round-trip < 1e-8 D");

    // Independent Lorentzian/Gaussian dye Status M unmix check (completely independent of ffpack_import.py)
    {
        std::array<Spectrum81, 3> indepDyes{};
        Spectrum81 indepBase{};
        for (size_t i = 0; i < kSpectralBands; ++i) {
            double wl = 380.0 + 5.0 * static_cast<double>(i);
            indepDyes[0][i] = static_cast<float>(1.0 / (1.0 + std::pow((wl - 655.0) / 48.0, 2.0)));
            indepDyes[1][i] = static_cast<float>(1.0 / (1.0 + std::pow((wl - 545.0) / 42.0, 2.0)));
            indepDyes[2][i] = static_cast<float>(1.0 / (1.0 + std::pow((wl - 445.0) / 38.0, 2.0)));
            indepBase[i]    = static_cast<float>(0.15 + 0.45 * std::exp(-0.5 * std::pow((wl - 460.0) / 55.0, 2.0)));
        }
        auto indepUnmix = BaseAwareDyeUnmixer::forBasis(indepDyes, indepBase, IntegralBasis::StatusM);
        std::array<double, 3> truth = {0.72, 1.15, 0.48};
        std::array<double, 3> directSmNet{};
        for (int c = 0; c < 3; ++c) {
            double sBase = 0.0, sGross = 0.0;
            for (size_t i = 0; i < kSpectralBands; ++i) {
                double w = isoStatusMWeights()[c][i];
                double dB = indepBase[i];
                double dT = dB + truth[0] * indepDyes[0][i] + truth[1] * indepDyes[1][i] + truth[2] * indepDyes[2][i];
                sBase  += w * std::exp(-dB * kLn10);
                sGross += w * std::exp(-dT * kLn10);
            }
            directSmNet[c] = (-std::log10(sGross)) - (-std::log10(sBase));
        }
        auto recIndep = indepUnmix.unmixNetDensity(directSmNet, false);
        for (int c = 0; c < 3; ++c) {
            EXPECT_NEAR(recIndep.analytical_net_d[c], truth[c], 1e-8, "independent Lorentzian Status M unmix < 1e-8 D");
        }
    }

    double maxPackUnmixDiff = 0.0;
    for (int i = 0; i <= 50; ++i) {
        float lh = -3.0f + 5.0f * (static_cast<float>(i) / 50.0f);
        for (int c = 0; c < 3; ++c) {
            maxPackUnmixDiff = std::max(maxPackUnmixDiff,
                std::abs(static_cast<double>(v500->hd_curves[c].evaluate(lh) - v500sm->hd_curves[c].evaluate(lh))));
        }
    }
    EXPECT_TRUE(maxPackUnmixDiff < 1e-4, "pack-level ISO Status M auto-unmixing matches AnalyticalNet < 1e-4 D");
    std::cout << "  [PASS] Hunt Table 14.1 Status M & S_H verified; RT=" << maxSmErr
              << " D, Pack Auto-Unmix=" << maxPackUnmixDiff << " D\n";
}

void testOracleDIRBleachBypassAndColorimetry(const AssetPackView& pack) {
    std::cout << "--- Test 4: Oracle Convergence, Neutral-Preserving DIR, Bleach-Bypass Silver & Jacobian ---\n";
    // One point at the red end lies on the line between its neighbours; whether it stays depends on
    // the compiler fusing multiply and add.
    const size_t hullEdges = spectralLocusHullEdges().size();
    EXPECT_TRUE(hullEdges == 40 || hullEdges == 41, "CIE 1931 5nm spectral locus convex hull has 40 or 41 edges");

    auto v500  = pack.resolveFilmStock("vision500t");
    auto v2383 = pack.resolveTransmissionPrint("vision2383");
    EXPECT_TRUE(v500 && v2383, "stocks loaded for oracle tests");
    if (!v500 || !v2383) return;

    // 4A. Neutral-axis DIR invariance across the ENTIRE -4..+4 EV exposure scale!
    double maxNeutralDirErr = 0.0;
    for (int i = 0; i <= 80; ++i) {
        double ev = -4.0 + 8.0 * (static_cast<double>(i) / 80.0);
        double h = std::pow(2.0, ev);
        auto withDir = simulateFilmFromExposurePoint({h, h, h}, *v500, true,  0.0);
        auto noDir   = simulateFilmFromExposurePoint({h, h, h}, *v500, false, 0.0);
        for (int c = 0; c < 3; ++c) {
            maxNeutralDirErr = std::max(maxNeutralDirErr, std::abs(withDir.net_d[c] - noDir.net_d[c]));
        }
    }
    EXPECT_TRUE(maxNeutralDirErr < 1e-12, "neutral-axis DIR reproduces datasheet curve identically across -4..+4 EV");

    // 4B. Saturated color MUST receive positive DIR interimage separation!
    auto redDir1 = simulateFilmPoint(kColorChecker2005Goldens[14].rec2020_d65, *v500, 0.0, true);
    auto redDir0 = simulateFilmPoint(kColorChecker2005Goldens[14].rec2020_d65, *v500, 0.0, false);
    double redSep1 = redDir1.net_d[0] - redDir1.net_d[1];
    double redSep0 = redDir0.net_d[0] - redDir0.net_d[1];
    EXPECT_TRUE(redSep1 > redSep0 + 0.02, "DIR boosts chromatic C-M separation on saturated Red patch");

    // 4C. Bleach-bypass retained metallic silver (channel 3 + Callier Q=1.45)
    auto bb0 = simulateFilmPoint({0.18, 0.18, 0.18}, *v500, 0.0, true, 0.0);
    auto bb5 = simulateFilmPoint({0.18, 0.18, 0.18}, *v500, 0.0, true, 0.5);
    EXPECT_NEAR(bb0.net_d[3], 0.0, 1e-12, "bleach_bypass=0 leaves zero metallic silver");
    EXPECT_TRUE(bb5.net_d[3] > 0.10, "bleach_bypass=0.5 deposits positive metallic silver density");
    auto Tbb0 = transmittanceSpectrumFP64(*v500->material, bb0.net_d, 0.0);
    auto Tbb5 = transmittanceSpectrumFP64(*v500->material, bb5.net_d, 0.0);
    auto Tbb5Cond = transmittanceSpectrumFP64(*v500->material, bb5.net_d, 1.0);
    EXPECT_TRUE(Tbb5[35] < Tbb0[35] * 0.65, "retained silver substantially attenuates mid-band transmittance");
    EXPECT_TRUE(Tbb5Cond[35] < Tbb5[35], "Callier specular factor (Q=1.45) further attenuates retained silver");

    // 4D. Max-entropy convergence across BabelColor 2005 + primaries + virtual AP0 negative channels
    std::vector<Vec3d> testColors;
    for (const auto& p : kColorChecker2005Goldens) testColors.push_back(p.rec2020_d65);
    testColors.push_back({1.0, 0.0, 0.0});
    testColors.push_back({0.0, 1.0, 0.0});
    testColors.push_back({0.0, 0.0, 1.0});
    testColors.push_back({1.0, 0.0, 1.0});
    testColors.push_back({0.0, 1.0, 1.0});
    testColors.push_back({1.0, 1.0, 0.0});
    testColors.push_back({1.2, -0.15, 0.05});

    double maxXyRes = 0.0;
    for (const auto& c : testColors) {
        auto r = upsampleSceneToFilmExposure(c, *v500);
        maxXyRes = std::max(maxXyRes, r.xy_residual);
        EXPECT_TRUE(r.exposure.x >= 0.0 && r.exposure.y >= 0.0 && r.exposure.z >= 0.0, "nonnegative exposure");
    }
    EXPECT_TRUE(maxXyRes < 1e-9, "FP64 max-entropy oracle converges < 1e-9 on all colors");

    // Exact 5nm D65 white point & tungsten/D65 mismatch
    auto d65Grid = exactXYZToNormFilmExposure(toVec3d(whitePointD65XYZ()), v500->spectral_sensitivities,
                                              illuminantD65Norm(), illuminantD65Norm());
    EXPECT_NEAR(d65Grid.exposure.x, 1.0, 1e-12, "exact 5nm D65 white point R == 1.0");
    EXPECT_NEAR(d65Grid.exposure.y, 1.0, 1e-12, "exact 5nm D65 white point G == 1.0");
    EXPECT_NEAR(d65Grid.exposure.z, 1.0, 1e-12, "exact 5nm D65 white point B == 1.0");

    auto mgUnbal = upsampleSceneToFilmExposure({0.18, 0.18, 0.18}, *v500, 0.0, false);
    EXPECT_TRUE(mgUnbal.exposure.z > mgUnbal.exposure.x * 1.5, "3200K tungsten film under D65 shifts strongly blue");

    // Bradford identity + 3200K->D65
    auto d65 = whitePointD65XYZ();
    auto t3200W = toArray3d(illuminantXYZ(planckianIlluminantNorm(3200.0f)));
    auto adaptedW = bradfordAdaptXYZ(t3200W, t3200W, d65);
    EXPECT_NEAR(adaptedW[0], d65[0], 1e-12, "Bradford 3200K->D65 X");
    EXPECT_NEAR(adaptedW[1], d65[1], 1e-12, "Bradford 3200K->D65 Y");
    EXPECT_NEAR(adaptedW[2], d65[2], 1e-12, "Bradford 3200K->D65 Z");

    // Analytic Film-to-Print Jacobian vs central finite differences
    auto lamp = planckianIlluminantNorm(3200.0f);
    std::array<double, 4> d0 = {0.75, 0.85, 0.90, 0.0};
    auto J = computeFilmToPrintJacobian(*v500->material, d0, v2383->spectral_sensitivities, lamp, 0.0);
    double maxJacErr = 0.0;
    const double eps = 1e-6;
    for (int k = 0; k < 3; ++k) {
        auto dp = d0; dp[k] += eps;
        auto dm = d0; dm[k] -= eps;
        auto sp = printFilmToTransmissionPrint(*v500->material, dp, *v2383, lamp, illuminantXenonProjectionNorm());
        auto sm = printFilmToTransmissionPrint(*v500->material, dm, *v2383, lamp, illuminantXenonProjectionNorm());
        for (int c = 0; c < 3; ++c) {
            double fd = (sp.print_log_h[c] - sm.print_log_h[c]) / (2.0 * eps);
            maxJacErr = std::max(maxJacErr, std::abs(J[c][k] - fd));
        }
    }
    EXPECT_TRUE(maxJacErr < 1e-7, "analytic Film-to-Print Jacobian matches finite differences < 1e-7");
    std::cout << "  [PASS] Neutral DIR err=" << maxNeutralDirErr << " D, Red DIR sep=" << redSep0 << "->" << redSep1
              << " D, BB5 Ag=" << bb5.net_d[3] << " D, maxXyRes=" << maxXyRes << ", maxJacErr=" << maxJacErr << "\n";
}

void testMultiMediumAndShippingGoldens(const AssetPackView& pack, bool isSyntheticPack) {
    std::cout << "--- Test 5: Multi-Medium Workflows & Shipping `fotufilm` Engine CIEDE2000 Goldens ---\n";
    auto v500  = pack.resolveFilmStock("vision500t");
    auto hp5   = pack.resolveFilmStock("hp5plus400");
    auto prov  = pack.resolveFilmStock("provia100f");
    auto v2383 = pack.resolveTransmissionPrint("vision2383");
    auto ra4   = pack.resolveReflectionPaper("ra4_color_paper");
    auto vcBw  = pack.resolveReflectionPaper("vc_bw_multigrade");
    EXPECT_TRUE(v500 && hp5 && prov && v2383 && ra4 && vcBw, "all stocks and output media resolved");
    if (!v500 || !hp5 || !prov || !v2383 || !ra4 || !vcBw) return;

    const auto& d65   = illuminantD65Norm();
    const auto& xenon = illuminantXenonProjectionNorm();
    const auto lamp3200 = planckianIlluminantNorm(3200.0f);

    // Solve additive cinema release printer lamp matching Vision 2383 LAD on Vision3 500T mid-grey
    auto mgTrans = transmittanceSpectrum(*v500->material, {
        v500->material->nominal_midgrey_d[0],
        v500->material->nominal_midgrey_d[1],
        v500->material->nominal_midgrey_d[2], 0.0
    }, 0.0);
    auto invGrossCurve = [&](int c, double targetNetStatusA) {
        // Locate logH where analytical curve matches unmixed target; for 2383 LAD aim, evaluate relative beam ratios
        double lo = -1.0, hi = 3.0;
        for (int it = 0; it < 50; ++it) {
            double mid = 0.5 * (lo + hi);
            if (v2383->hd_curves[c].evaluate(static_cast<float>(mid)) < targetNetStatusA) lo = mid;
            else hi = mid;
        }
        return 0.5 * (lo + hi);
    };
    std::array<double, 3> targetRelE = {1.0, 1.0, 1.0};
    if (v2383->has_lad_aim) {
        if (v2383->curves_are_status_a) {
            for (int c = 0; c < 3; ++c) {
                double netLad = static_cast<double>(v2383->hd_curves[c].evaluate(0.0f));
                double dMin = std::max(static_cast<double>(v2383->nominal_lad_status_a[c]) - netLad, 0.0);
                double refLh = invGrossCurve(c, std::max(1.0 - dMin, 0.05));
                targetRelE[c] = std::pow(10.0, 0.0 - refLh);
            }
        } else {
            std::array<Spectrum81, 3> d2383 = {
                v2383->material->unit_dyes[0], v2383->material->unit_dyes[1], v2383->material->unit_dyes[2]
            };
            auto sa = BaseAwareDyeUnmixer::forBasis(d2383, v2383->material->base_mask_spectrum, IntegralBasis::StatusA);
            auto refAnal = sa.unmixGrossDensity({1.0, 1.0, 1.0}, false).analytical_net_d;
            for (int c = 0; c < 3; ++c) {
                double ladLh = invGrossCurve(c, v2383->material->nominal_midgrey_d[c]);
                double refLh = invGrossCurve(c, refAnal[c]);
                targetRelE[c] = std::pow(10.0, ladLh - refLh);
            }
        }
    }
    Spectrum81 addPrinterLamp = solveAdditiveReleasePrinterLamp(mgTrans, v2383->spectral_sensitivities, targetRelE);

    // 5A. End-to-End Neutral Ramp (11 steps, -4..+2 EV): Vision3 500T -> Vision 2383 vs Shipping Engine Goldens
    double sumDeRamp2383 = 0.0, maxDeRamp2383 = 0.0;
    for (size_t i = 0; i < kNeutralRampGoldens.size(); ++i) {
        const auto& step = kNeutralRampGoldens[i];
        auto dev = simulateFilmPoint({step.linear_y, step.linear_y, step.linear_y}, *v500, 0.0, true, 0.0);
        auto pr = printFilmToTransmissionPrint(*v500->material, dev.net_d, *v2383, addPrinterLamp, xenon, {0, 0, 0}, 0.0, true);
        // Match Display P3 [0,1] TIFF delivery boundary used by shipping golden export
        auto p3 = xyzToDisplayP3(toArray3d(pr.xyz_d65));
        for (double& ch : p3) ch = std::clamp(ch, 0.0, 1.0);
        CIELab lab = xyzToLabD65(toVec3d(displayP3ToXYZ(p3)));
        double de = ciede2000(lab, step.shipping_v500_2383);
        sumDeRamp2383 += de;
        maxDeRamp2383 = std::max(maxDeRamp2383, de);
    }
    double meanDeRamp2383 = sumDeRamp2383 / static_cast<double>(kNeutralRampGoldens.size());

    // 5B. ColorChecker 2005 (24 patches):
    //     (i)  Shipping compatibility check: isolates shared physics (H&D + neutral-preserving QDI DIR + 500T dyes
    //          + additive release printer + Vision 2383 curves/dyes + 5400K xenon LAD viewing) under fotufilm-engine's
    //          3D runtime Status A PrintDyeUnmix convention -> MUST pass mean dE00 < 1.0, max < 2.5!
    //     (ii) Modular engine canonical model (load-time 1D neutral-step-wedge unmixing = physically independent
    //          chemical layers, no negative cross-layer dye destruction) -> verified against RA-4 & multi-medium gates,
    //          logging exact chromatic delta vs legacy 3D PrintDyeUnmix.
    std::array<Spectrum81, 3> dyes2383 = {
        v2383->material->unit_dyes[0], v2383->material->unit_dyes[1], v2383->material->unit_dyes[2]
    };
    auto sa2383 = BaseAwareDyeUnmixer::forBasis(dyes2383, v2383->material->base_mask_spectrum, IntegralBasis::StatusA);

    double sumDeCCCompat = 0.0, maxDeCCCompat = 0.0;
    int worstCompatIdx = 0;
    double sumDeCC1D = 0.0, maxDeCC1D = 0.0;
    double sumDeCCE2E = 0.0, maxDeCCE2E = 0.0;
    std::array<CIELab, 24> lab2383{};
    std::array<CIELab, 24> labRA4{};
    EnlargerExposurePass ra4Pass{lamp3200, flatUnitSpectrum(), 0.0, 0.0};
    for (size_t i = 0; i < 24; ++i) {
        const auto& gp = kColorChecker2005Goldens[i];
        auto devShipExp = simulateFilmFromExposurePoint(gp.shipping_v500_exp, *v500, true, 0.0);
        auto prShipExp  = printFilmToTransmissionPrint(*v500->material, devShipExp.net_d, *v2383, addPrinterLamp, xenon, {0, 0, 0}, 0.0, true);

        // (i) Exact 3D runtime Status A PrintDyeUnmix check matching shipping SpectralModel.swift:
        double deCompat = 0.0;
        if (v2383->curves_are_status_a) {
            auto p3Compat = xyzToDisplayP3(toArray3d(prShipExp.xyz_d65));
            for (double& ch : p3Compat) ch = std::clamp(ch, 0.0, 1.0);
            CIELab labCompat = xyzToLabD65(toVec3d(displayP3ToXYZ(p3Compat)));
            deCompat = ciede2000(labCompat, gp.shipping_v500_2383);
        } else {
            std::array<double, 3> saIndep{};
            for (int c = 0; c < 3; ++c) {
                float lh = static_cast<float>(prShipExp.print_log_h[c]);
                std::array<double, 3> neutAtC = {
                    v2383->hd_curves[0].evaluate(lh),
                    v2383->hd_curves[1].evaluate(lh),
                    v2383->hd_curves[2].evaluate(lh)
                };
                saIndep[c] = sa2383.forwardNetDensity(neutAtC)[c];
            }
            auto d3D = sa2383.unmixNetDensity(saIndep, false).analytical_net_d;
            auto evalRawXYZ = [&](const std::array<double, 4>& d) {
                auto Tp = transmittanceSpectrumFP64(*v2383->material, d, 0.0);
                double X = 0.0, Y = 0.0, Z = 0.0;
                for (size_t w = 0; w < kSpectralBands; ++w) {
                    double s = static_cast<double>(xenon[w]) * Tp[w];
                    X += s * static_cast<double>(cieXBar()[w]);
                    Y += s * static_cast<double>(cieYBar()[w]);
                    Z += s * static_cast<double>(cieZBar()[w]);
                }
                return std::array<double, 3>{X, Y, Z};
            };
            std::array<double, 4> ladD = {
                v2383->material->nominal_midgrey_d[0],
                v2383->material->nominal_midgrey_d[1],
                v2383->material->nominal_midgrey_d[2], 0.0
            };
            auto rawClear = evalRawXYZ({0.0, 0.0, 0.0, 0.0});
            auto rawLad   = evalRawXYZ(ladD);
            auto rawPix3D = evalRawXYZ({d3D[0], d3D[1], d3D[2], 0.0});
            double normClearY = std::max(rawClear[1], 1e-12);
            double normLadY   = std::max(rawLad[1], 1e-12);
            std::array<double, 3> ladWhite = {rawLad[0] / normLadY, 1.0, rawLad[2] / normLadY};
            auto d65W = whitePointD65XYZ();
            auto clearAdapt = bradfordAdaptXYZ({rawClear[0]/normClearY, rawClear[1]/normClearY, rawClear[2]/normClearY}, ladWhite, d65W);
            auto clearP3 = xyzToDisplayP3(clearAdapt);
            double gainP3 = 1.0 / std::max({clearP3[0], clearP3[1], clearP3[2], 1e-6});
            auto pixAdapt3D = bradfordAdaptXYZ({rawPix3D[0]/normClearY, rawPix3D[1]/normClearY, rawPix3D[2]/normClearY}, ladWhite, d65W);
            auto p3Compat = xyzToDisplayP3({pixAdapt3D[0]*gainP3, pixAdapt3D[1]*gainP3, pixAdapt3D[2]*gainP3});
            for (double& ch : p3Compat) ch = std::clamp(ch, 0.0, 1.0);
            CIELab labCompat = xyzToLabD65(toVec3d(displayP3ToXYZ(p3Compat)));
            deCompat = ciede2000(labCompat, gp.shipping_v500_2383);
        }
        sumDeCCCompat += deCompat;
        if (deCompat > maxDeCCCompat) { maxDeCCCompat = deCompat; worstCompatIdx = static_cast<int>(i); }

        // (ii) Canonical 1D load-time neutral-unmixed physical model delta vs shipping 3D PrintDyeUnmix
        auto p3_1D = xyzToDisplayP3(toArray3d(prShipExp.xyz_d65));
        for (double& ch : p3_1D) ch = std::clamp(ch, 0.0, 1.0);
        double de1D = ciede2000(xyzToLabD65(toVec3d(displayP3ToXYZ(p3_1D))), gp.shipping_v500_2383);
        sumDeCC1D += de1D;
        maxDeCC1D = std::max(maxDeCC1D, de1D);

        // End-to-end max-entropy multi-medium check (same DevelopedFilm -> 2383 AND -> RA-4)
        auto devME = simulateFilmPoint(gp.rec2020_d65, *v500, 0.0, true, 0.0);
        auto pr2383ME = printFilmToTransmissionPrint(*v500->material, devME.net_d, *v2383, addPrinterLamp, xenon, {0, 0, 0}, 0.0, true);
        auto prRA4ME  = printFilmToReflectionPaperSplitGrade(*v500->material, devME.net_d, *ra4, {&ra4Pass, 1}, d65);
        lab2383[i] = xyzToLabD65(pr2383ME.xyz_d65);
        labRA4[i]  = xyzToLabD65(prRA4ME.xyz_d65);

        auto p3_E2E = xyzToDisplayP3(toArray3d(pr2383ME.xyz_d65));
        for (double& ch : p3_E2E) ch = std::clamp(ch, 0.0, 1.0);
        double deE2E = ciede2000(xyzToLabD65(toVec3d(displayP3ToXYZ(p3_E2E))), gp.shipping_v500_2383);
        sumDeCCE2E += deE2E;
        maxDeCCE2E = std::max(maxDeCCE2E, deE2E);
    }
    double meanDeCCCompat = sumDeCCCompat / 24.0;
    double meanDeCC1D     = sumDeCC1D / 24.0;
    double meanDeCCE2E    = sumDeCCE2E / 24.0;

    // 5C. Provia 100F Positive Reversal Neutral Ramp (-4..+1 EV, 10 steps) + logged +2 EV highlight shoulder step
    //     Uses reference-exposure 18% grey viewing white balance matching `provia100f --paper screen --digital-reference reference-exposure`.
    //     Note on step 11 (+2 EV): shipping applies an SDR display highlight shoulder whereas our linear DirectView oracle
    //     preserves unclipped slide transmittance (~3.9 dE00 lighter than shipping at +2 EV, not clipped).
    auto provGrey = simulateFilmPoint({0.18, 0.18, 0.18}, *prov, 0.0, false);
    auto provGreyXYZ = directViewFilmXYZ(*prov->material, provGrey.net_d, d65, false, false, 0.0);
    auto provGreyP3  = xyzToDisplayP3(toArray3d(provGreyXYZ));
    std::array<double, 3> provBal = {0.18 / provGreyP3[0], 0.18 / provGreyP3[1], 0.18 / provGreyP3[2]};
    double sumDeProvia = 0.0, maxDeProvia = 0.0, deProviaPlus2 = 0.0;
    for (size_t i = 0; i < kNeutralRampGoldens.size(); ++i) {
        const auto& step = kNeutralRampGoldens[i];
        auto dev = simulateFilmPoint({step.linear_y, step.linear_y, step.linear_y}, *prov, 0.0, false);
        auto xyz = directViewFilmXYZ(*prov->material, dev.net_d, d65, false, false, 0.0);
        auto p3  = xyzToDisplayP3(toArray3d(xyz));
        for (int c = 0; c < 3; ++c) p3[c] = std::clamp(p3[c] * provBal[c], 0.0, 1.0);
        CIELab lab = xyzToLabD65(toVec3d(displayP3ToXYZ(p3)));
        double de = ciede2000(lab, step.shipping_provia);
        if (i < 10) {
            sumDeProvia += de;
            maxDeProvia = std::max(maxDeProvia, de);
        } else {
            deProviaPlus2 = de;
        }
    }
    double meanDeProvia = sumDeProvia / 10.0;

    if (!isSyntheticPack) {
        EXPECT_TRUE(meanDeRamp2383 < 1.0 && maxDeRamp2383 < 2.5,
                    "500T->2383 neutral ramp matches shipping fotufilm (mean dE00 < 1.0, max < 2.5)");
        EXPECT_TRUE(meanDeCCCompat < 1.0 && maxDeCCCompat < 2.5,
                    "500T->2383 ColorChecker 2005 compat projection (3D PrintDyeUnmix + shipping exp) < 1.0 mean / < 2.5 max");
        EXPECT_TRUE(meanDeCC1D < 4.0 && maxDeCC1D < 8.0,
                    "500T->2383 ColorChecker 2005 canonical 1D-load-time print delta bounded (< 4.0 mean / < 8.0 max)");
        EXPECT_TRUE(meanDeCCE2E < 5.5 && maxDeCCE2E < 12.0,
                    "500T->2383 ColorChecker 2005 true end-to-end oracle (max-entropy + 1D-unmix) delta bounded");
        EXPECT_TRUE(meanDeProvia < 1.0 && maxDeProvia < 2.5,
                    "Provia 100F neutral ramp (-4..+1 EV) matches shipping fotufilm (mean dE00 < 1.0, max < 2.5)");
    }

    // Monotonic grey ramps and primary hues
    for (int i = 18; i < 23; ++i) {
        EXPECT_TRUE(lab2383[i].L > lab2383[i + 1].L, "Vision 2383 grey ramp strictly decreasing L*");
        EXPECT_TRUE(labRA4[i].L  > labRA4[i + 1].L,  "RA-4 paper grey ramp strictly decreasing L*");
    }
    EXPECT_TRUE(lab2383[14].a > 20.0 && lab2383[13].a < -15.0 && lab2383[12].b < -15.0 && lab2383[15].b > 30.0,
                "Vision 2383 primary hues correct in CIELAB");
    EXPECT_TRUE(labRA4[14].a > 15.0 && labRA4[13].a < -10.0 && labRA4[12].b < -10.0 && labRA4[15].b > 25.0,
                "RA-4 paper primary hues correct in CIELAB");

    // Provia polarity check
    auto provWhite = simulateFilmPoint(kColorChecker2005Goldens[18].rec2020_d65, *prov);
    auto provBlack = simulateFilmPoint(kColorChecker2005Goldens[23].rec2020_d65, *prov);
    EXPECT_TRUE(provWhite.net_d[1] < provGrey.net_d[1] && provGrey.net_d[1] < provBlack.net_d[1],
                "Provia 100F positive polarity: D(white) < D(grey) < D(black)");

    // 5D. HP5 Plus 400 Mono -> Variable-Contrast Split-Grade B&W Fiber Paper
    // Check realistic VC paper invariants: partial blue sensitivity on soft emulsion + capped white-light Dmax <= 2.20 D
    EXPECT_TRUE(vcBw->components.size() == 2, "vc_bw_multigrade has 2 emulsion components");
    float softBlueSens = vcBw->components[0].spectral_sensitivities[0][(430 - 380) / 5];
    EXPECT_TRUE(softBlueSens >= 0.25f, "vc_soft_green retains realistic partial AgX blue sensitivity (>= 0.25 at 430nm)");
    EnlargerExposurePass whiteBlast{lamp3200, flatUnitSpectrum(), 8.0, 0.0};
    auto maxPrint = printFilmToReflectionPaperSplitGrade(*hp5->material, {0.0, 0.0, 0.0, 0.0}, *vcBw, {&whiteBlast, 1}, d65);
    EXPECT_TRUE(maxPrint.paper_net_d[0] <= 2.201, "vc_bw_multigrade white-light Dmax capped <= 2.20 D");

    Spectrum81 yellowFilter{};
    Spectrum81 magentaFilter{};
    for (size_t w = 0; w < kSpectralBands; ++w) {
        float wl = kSpectralMinNm + kSpectralStepNm * static_cast<float>(w);
        yellowFilter[w]  = (wl >= 490.0f) ? 0.98f : 0.01f;
        magentaFilter[w] = (wl <= 470.0f || wl >= 600.0f) ? 0.98f : 0.01f;
    }
    auto hp5Light = simulateFilmPoint(kColorChecker2005Goldens[19].rec2020_d65, *hp5);
    auto hp5Mid   = simulateFilmPoint(kColorChecker2005Goldens[21].rec2020_d65, *hp5);
    auto hp5Dark  = simulateFilmPoint(kColorChecker2005Goldens[22].rec2020_d65, *hp5);

    EnlargerExposurePass softPass{lamp3200, yellowFilter, 0.0, 0.0};
    EnlargerExposurePass hardPass{lamp3200, magentaFilter, 0.0, 0.0};
    std::array<EnlargerExposurePass, 2> splitPasses = {{
        {lamp3200, yellowFilter,  -1.0, 0.0},
        {lamp3200, magentaFilter, -1.0, 0.0}
    }};
    auto softLight  = printFilmToReflectionPaperSplitGrade(*hp5->material, hp5Light.net_d, *vcBw, {&softPass, 1}, d65);
    auto softDark   = printFilmToReflectionPaperSplitGrade(*hp5->material, hp5Dark.net_d,  *vcBw, {&softPass, 1}, d65);
    auto hardLight  = printFilmToReflectionPaperSplitGrade(*hp5->material, hp5Light.net_d, *vcBw, {&hardPass, 1}, d65);
    auto hardDark   = printFilmToReflectionPaperSplitGrade(*hp5->material, hp5Dark.net_d,  *vcBw, {&hardPass, 1}, d65);
    auto splitLight = printFilmToReflectionPaperSplitGrade(*hp5->material, hp5Light.net_d, *vcBw, splitPasses, d65);
    auto splitDark  = printFilmToReflectionPaperSplitGrade(*hp5->material, hp5Dark.net_d,  *vcBw, splitPasses, d65);

    double contrastSoft  = softDark.paper_net_d[0]  - softLight.paper_net_d[0];
    double contrastSplit = splitDark.paper_net_d[0] - splitLight.paper_net_d[0];
    double contrastHard  = hardDark.paper_net_d[0]  - hardLight.paper_net_d[0];
    EXPECT_TRUE(contrastSoft > 0.10, "VC soft grade has positive contrast");
    EXPECT_TRUE(contrastHard > contrastSoft * 1.5, "VC hard grade has markedly higher contrast than soft grade");
    EXPECT_TRUE(contrastSplit > contrastSoft && contrastSplit < contrastHard,
                "VC 2-pass split-grade contrast sits strictly between soft and hard grades");

    std::array<EnlargerExposurePass, 2> twoHalves = {{
        {lamp3200, yellowFilter, -1.0, 0.0},
        {lamp3200, yellowFilter, -1.0, 0.0}
    }};
    auto singleFull = printFilmToReflectionPaperSplitGrade(*hp5->material, hp5Mid.net_d, *vcBw, {&softPass, 1}, d65);
    auto splitEqual = printFilmToReflectionPaperSplitGrade(*hp5->material, hp5Mid.net_d, *vcBw, twoHalves, d65);
    EXPECT_NEAR(singleFull.paper_net_d[0], splitEqual.paper_net_d[0], 1e-12,
                "linear latent exposure sum: 0.5*t + 0.5*t == 1.0*t exact");

    // Re-time condenser enlarger exposure so 18% mid-grey lands on the same paper density as diffuse head
    double condRetimeStops = (hp5->material->callier_q[0] - 1.0) * hp5Mid.net_d[0] / std::log10(2.0);
    EnlargerExposurePass softCondenser{lamp3200, yellowFilter, condRetimeStops, 1.0};
    auto condLight = printFilmToReflectionPaperSplitGrade(*hp5->material, hp5Light.net_d, *vcBw, {&softCondenser, 1}, d65);
    auto condDark  = printFilmToReflectionPaperSplitGrade(*hp5->material, hp5Dark.net_d,  *vcBw, {&softCondenser, 1}, d65);
    double contrastCond = condDark.paper_net_d[0] - condLight.paper_net_d[0];
    EXPECT_TRUE(contrastCond > contrastSoft * 1.25, "Callier condenser head (Q=1.42, re-timed) boosts B&W negative contrast over diffuse");

    if (isSyntheticPack) {
        std::printf("  [SKIP] Shipping Golden Parity (synthetic pack — real open stocks not supplied)\n");
    } else {
        std::printf("  [PASS] Shipping Golden Parity (open real stocks, fotufilm-engine 10eed5df):\n");
        std::printf("    500T->2383 Neutral Ramp (11 steps): mean=%.3f dE00, max=%.3f dE00\n", meanDeRamp2383, maxDeRamp2383);
        std::printf("    500T->2383 ColorChecker 2005 (compat 3D-unmix + shipping exp): mean=%.3f dE00, max=%.3f dE00 (worst #%d %s)\n",
                    meanDeCCCompat, maxDeCCCompat, worstCompatIdx + 1, kColorChecker2005Goldens[worstCompatIdx].name);
        std::printf("    500T->2383 ColorChecker 2005 (canonical 1D-unmix print delta): mean=%.3f dE00, max=%.3f dE00\n",
                    meanDeCC1D, maxDeCC1D);
        std::printf("    500T->2383 ColorChecker 2005 (true end-to-end max-entropy+1D delta): mean=%.3f dE00, max=%.3f dE00\n",
                    meanDeCCE2E, maxDeCCE2E);
        std::printf("    Provia 100F Neutral Ramp (-4..+1 EV, 10 steps): mean=%.3f dE00, max=%.3f dE00 (+2 EV linear-vs-shoulder delta=%.3f)\n",
                    meanDeProvia, maxDeProvia, deProviaPlus2);
    }
    std::printf("    VC B&W Fiber: whiteDmax=%.4f D, softBlueSens=%.2f, DeltaD soft=%.3f / split=%.3f / hard=%.3f / cond=%.3f\n",
                maxPrint.paper_net_d[0], softBlueSens, contrastSoft, contrastSplit, contrastHard, contrastCond);
}

// The stock profile states each layer's emulsion MTF as share * G(primary) + (1 - share) * G(secondary).
void testTwoScaleEmulsionMtf(const AssetPackView& pack, bool isSyntheticPack) {
    std::cout << "--- Test 6: Two-Scale Emulsion MTF Resolution ---\n";
    using film::graph::resolveEmulsionMtf;
    film::assets::ResolvedFilmStock s{};
    s.mtf_sigma_mm = {0.0086f, 0.0059f, 0.0083f};

    // One scale: exactly the single primary blur.
    auto one = resolveEmulsionMtf(s, true, 125.0f);
    EXPECT_TRUE(!one.two_scale && one.secondary_radius == 0, "share 1 resolves to one blur scale");
    EXPECT_TRUE(one.primary_radius == 4, "primary radius is ceil(3 sigma px)");
    EXPECT_TRUE(resolveEmulsionMtf(s, false, 125.0f).primary_radius == 0, "disabled MTF resolves to no blur");

    // Two scales, the second large enough to blur.
    s.mtf_primary_share = {0.54f, 0.57f, 0.37f};
    s.mtf_secondary_sigma_mm = {0.0029f, 0.0017f, 0.0021f};
    auto two = resolveEmulsionMtf(s, true, 250.0f);
    EXPECT_TRUE(two.two_scale && two.secondary_radius == 3, "second scale above a pixel gets its own blur");
    EXPECT_NEAR(two.share[2], 0.37f, 1e-6f, "primary share carried per layer");
    EXPECT_NEAR(two.secondary_px[0], 0.0029f * 250.0f, 1e-5f, "secondary sigma in pixels");

    // The user's film softness scales both blurs and leaves their shares alone.
    auto twice = resolveEmulsionMtf(s, true, 250.0f, 2.0f);
    EXPECT_NEAR(twice.primary_px[0], 2.0f * two.primary_px[0], 1e-5f, "softness 2 doubles the primary blur");
    EXPECT_NEAR(twice.secondary_px[2], 2.0f * two.secondary_px[2], 1e-5f, "softness 2 doubles the second blur");
    EXPECT_TRUE(twice.share[2] == two.share[2], "softness leaves the primary share alone");
    EXPECT_TRUE(resolveEmulsionMtf(s, true, 250.0f, 1.0f).primary_px[1] == two.primary_px[1],
                "softness 1 is the film's own blur exactly");
    EXPECT_TRUE(resolveEmulsionMtf(s, true, 250.0f, 0.0f).primary_radius == 0, "softness 0 resolves to no blur");

    // Second scale under the kernels' 0.05 px identity threshold: blended with the unblurred exposure.
    auto fine = resolveEmulsionMtf(s, true, 12.0f);
    EXPECT_TRUE(fine.two_scale && fine.secondary_radius == 0 && fine.primary_radius > 0,
                "sub-pixel second scale is the identity");

    // A layer at share 1 ignores its secondary value.
    s.mtf_primary_share = {1.0f, 0.5f, 1.0f};
    s.mtf_secondary_sigma_mm = {0.5f, 0.002f, 0.5f};
    auto mixed = resolveEmulsionMtf(s, true, 250.0f);
    EXPECT_TRUE(mixed.two_scale && mixed.secondary_radius == 2, "only layers with a second scale size its blur");
    EXPECT_NEAR(mixed.secondary_px[0], 0.0f, 1e-9f, "share-1 layer has no secondary blur");

    // Only the second scale blurs: it becomes the primary, with the complementary share.
    s.mtf_sigma_mm = {0.0f, 0.0f, 0.0f};
    s.mtf_primary_share = {0.25f, 0.25f, 0.25f};
    s.mtf_secondary_sigma_mm = {0.004f, 0.004f, 0.004f};
    auto swapped = resolveEmulsionMtf(s, true, 250.0f);
    EXPECT_TRUE(swapped.two_scale && swapped.primary_radius == 3 && swapped.secondary_radius == 0,
                "a lone secondary scale is blurred as the primary");
    EXPECT_NEAR(swapped.share[1], 0.75f, 1e-6f, "its weight is the complement of the primary share");

    if (!isSyntheticPack) {
        // The open catalogue carries both single-Gaussian (T-Max 100) and two-scale stocks.
        if (auto single = pack.resolveFilmStock("tmax100")) {
            EXPECT_TRUE(single->mtf_primary_share[0] == 1.0f, "single-Gaussian stock keeps share 1");
            EXPECT_TRUE(single->turb_strength_rgb[0] > 0.03f && single->turb_wide_sigma_mm[0] > single->turb_near_sigma_mm[0],
                        "single-Gaussian stock carries Frieser emulsion turbidity skirt");
        }
        if (auto gold = pack.resolveFilmStock("gold200")) {
            bool ok = true;
            for (int c = 0; c < 3; ++c) {
                ok = ok && gold->mtf_primary_share[c] > 0.0f && gold->mtf_primary_share[c] < 1.0f &&
                     gold->mtf_secondary_sigma_mm[c] > 0.0f &&
                     gold->mtf_secondary_sigma_mm[c] < gold->mtf_sigma_mm[c];
            }
            EXPECT_TRUE(ok, "unfitted catalog stock (gold200) receives family-matched two-scale fine MTF");
            EXPECT_TRUE(gold->turb_strength_rgb[0] > gold->turb_strength_rgb[1] &&
                        gold->turb_strength_rgb[1] > gold->turb_strength_rgb[2] &&
                        gold->turb_strength_rgb[2] > 0.02f,
                        "color negative Frieser turbidity is depth-ordered (R > G > B > 0)");
        }
        if (auto dual = pack.resolveFilmStock("portra400")) {
            bool ok = true;
            for (int c = 0; c < 3; ++c) {
                ok = ok && dual->mtf_primary_share[c] > 0.0f && dual->mtf_primary_share[c] < 1.0f &&
                     dual->mtf_secondary_sigma_mm[c] > 0.0f &&
                     dual->mtf_secondary_sigma_mm[c] < dual->mtf_sigma_mm[c];
            }
            EXPECT_TRUE(ok, "two-scale stock carries its share and secondary sigma into the pack");
        }
        if (auto cs800 = pack.resolveFilmStock("cinestill800t")) {
            EXPECT_TRUE(cs800->has_halo_return_matrix, "cinestill800t carries row-normalized halationReturnMatrix");
            for (int r = 0; r < 3; ++r) {
                float rowSum = cs800->halo_return_matrix_3x3[r * 3 + 0] +
                               cs800->halo_return_matrix_3x3[r * 3 + 1] +
                               cs800->halo_return_matrix_3x3[r * 3 + 2];
                EXPECT_NEAR(rowSum, 1.0f, 1e-4f, "halationReturnMatrix row sums to 1");
            }
        }
    }
}

} // namespace

int main(int argc, char** argv) {
    if (argc < 2) {
        std::cerr << "Usage: " << argv[0] << " <path/to/test_open_pack.ffpack> [--synthetic-pack]\n";
        return 2;
    }
    const std::string packPath = argv[1];
    const bool isSyntheticPack = (argc >= 3 && std::string(argv[2]) == "--synthetic-pack");

    testDensityEncodingAndNaNSafety();

    std::vector<uint8_t> packBytes;
    testPackVerificationAndSecurity(packPath, packBytes);

    if (auto pack = AssetPackView::mountBuffer(packBytes)) {
        testBaseAwareUnmixingAndHuntTable(*pack);
        testOracleDIRBleachBypassAndColorimetry(*pack);
        testMultiMediumAndShippingGoldens(*pack, isSyntheticPack);
        testTwoScaleEmulsionMtf(*pack, isSyntheticPack);
    }

    if (g_failures > 0) {
        std::cerr << "\n[PHASE 0 RESULT] FAILED with " << g_failures << " failure(s).\n";
        return 1;
    }
    std::cout << "\n[PHASE 0 RESULT] ALL FOUNDATION TESTS PASSED (0 failures).\n";
    return 0;
}
