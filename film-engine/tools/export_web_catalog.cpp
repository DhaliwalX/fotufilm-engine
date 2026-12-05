// Exports a resolved JSON film catalog from a compiled .ffpack using the exact C++
// AssetPackView, SpectralLUT helpers, and canonical DigitalOutput anchor/gamma math.
// Consumed by web/src/vogel-webgpu-developer.js so Chrome/Safari WebGPU matches C++ Metal.

#include "film/assets/pack_loader.hpp"
#include "film/assets/spectral.hpp"
#include "film/graph/gpu_params.hpp"
#include "film/graph/spectral_lut_cache.hpp"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdio>
#include <fstream>
#include <iomanip>
#include <iostream>
#include <sstream>
#include <string>
#include <vector>

namespace {

using namespace film::core;
using namespace film::assets;
using namespace film::graph;

std::string jsonEscape(const std::string& s) {
    std::string out;
    out.reserve(s.size() + 4);
    for (char c : s) {
        if (c == '\\') out += "\\\\";
        else if (c == '"') out += "\\\"";
        else if (c == '\n') out += "\\n";
        else if (c == '\r') out += "\\r";
        else if (c == '\t') out += "\\t";
        else out.push_back(c);
    }
    return out;
}

void writeFloatArray(std::ostream& os, const float* data, size_t n) {
    os << '[';
    for (size_t i = 0; i < n; ++i) {
        if (i) os << ',';
        float v = std::isfinite(data[i]) ? data[i] : 0.0f;
        char buf[32];
        std::snprintf(buf, sizeof(buf), "%.6g", static_cast<double>(v));
        os << buf;
    }
    os << ']';
}

void sampleCurves256(const std::array<SampledCurve1D, 3>& curves,
                     float& outMin, float& outMax,
                     std::array<std::array<float, 256>, 3>& out256)
{
    float lo = -4.0f, hi = 3.0f;
    bool have = false;
    for (int c = 0; c < 3; ++c) {
        if (!curves[c].log_h.empty()) {
            if (!have) {
                lo = curves[c].log_h.front();
                hi = curves[c].log_h.back();
                have = true;
            } else {
                lo = std::min(lo, curves[c].log_h.front());
                hi = std::max(hi, curves[c].log_h.back());
            }
        }
    }
    if (hi <= lo + 1e-4f) { lo = -4.0f; hi = 3.0f; }
    lo = std::max(lo, -4.5f);
    hi = std::min(hi,  3.5f);
    outMin = lo;
    outMax = hi;
    for (int c = 0; c < 3; ++c) {
        for (int i = 0; i < 256; ++i) {
            float x = lo + (hi - lo) * (static_cast<float>(i) / 255.0f);
            out256[c][i] = curves[c].evaluate(x);
        }
    }
}

void samplePaperCurves256(const std::vector<SampledCurve1D>& curves,
                          float& outMin, float& outMax,
                          std::array<std::array<float, 256>, 3>& out256)
{
    std::array<SampledCurve1D, 3> arr{};
    for (int c = 0; c < 3; ++c) {
        if (static_cast<size_t>(c) < curves.size()) arr[c] = curves[c];
        else if (!curves.empty()) arr[c] = curves[0];
    }
    sampleCurves256(arr, outMin, outMax, out256);
}

}  // namespace

int main(int argc, char** argv) {
    if (argc < 3) {
        std::cerr << "Usage: export_web_catalog <pack.ffpack> <out_catalog.json>\n";
        return 1;
    }

    auto packOpt = AssetPackView::loadFile(argv[1]);
    if (!packOpt) {
        std::cerr << "Failed to load .ffpack: " << argv[1] << "\n";
        return 2;
    }
    const auto& pack = *packOpt;

    std::ofstream os(argv[2], std::ios::binary);
    if (!os) {
        std::cerr << "Failed to open output: " << argv[2] << "\n";
        return 3;
    }

    const auto& cieX = cieXBar();
    const auto& cieY = cieYBar();
    const auto& cieZ = cieZBar();
    const auto& d65 = illuminantD65Norm();
    const auto t3200 = planckianIlluminantNorm(3200.0f);
    const auto d50 = planckianIlluminantNorm(5003.0f);
    const auto& xenon = illuminantXenonProjectionNorm();
    const auto wp = whitePointD65XYZ();
    const auto edges = spectralLocusHullEdges();
    const auto statusM = isoStatusMWeights();
    const auto statusA = isoStatusAWeights();
    const auto telecine = smpteRp180TelecineWeights();
    Spectrum81 eqEnergy{};
    eqEnergy.fill(1.0f);

    os << "{\"version\":1,\"shared\":{";
    os << "\"cie_x\":"; writeFloatArray(os, cieX.data(), kSpectralBands);
    os << ",\"cie_y\":"; writeFloatArray(os, cieY.data(), kSpectralBands);
    os << ",\"cie_z\":"; writeFloatArray(os, cieZ.data(), kSpectralBands);
    os << ",\"d65\":"; writeFloatArray(os, d65.data(), kSpectralBands);
    os << ",\"t3200\":"; writeFloatArray(os, t3200.data(), kSpectralBands);
    os << ",\"d50\":"; writeFloatArray(os, d50.data(), kSpectralBands);
    os << ",\"xenon5400\":"; writeFloatArray(os, xenon.data(), kSpectralBands);
    float wpF[3] = {static_cast<float>(wp[0]), static_cast<float>(wp[1]), static_cast<float>(wp[2])};
    os << ",\"white_d65_xyz\":"; writeFloatArray(os, wpF, 3);
    os << ",\"hull_edges\":[";
    for (size_t i = 0; i < edges.size(); ++i) {
        if (i) os << ',';
        float e[4] = {edges[i].ax, edges[i].ay, edges[i].nx_out, edges[i].ny_out};
        writeFloatArray(os, e, 4);
    }
    os << "],\"status_m\":[";
    for (int c = 0; c < 3; ++c) { if (c) os << ','; writeFloatArray(os, statusM[c].data(), kSpectralBands); }
    os << "],\"status_a\":[";
    for (int c = 0; c < 3; ++c) { if (c) os << ','; writeFloatArray(os, statusA[c].data(), kSpectralBands); }
    os << "],\"telecine_rp180\":[";
    for (int c = 0; c < 3; ++c) { if (c) os << ','; writeFloatArray(os, telecine[c].data(), kSpectralBands); }
    os << "]},\"stocks\":{";

    auto stockIds = pack.listFilmStockIds();
    bool first = true;
    for (const auto& sid : stockIds) {
        auto sOpt = pack.resolveFilmStock(sid, 0.0f);
        if (!sOpt || !sOpt->material) continue;
        const auto& s = *sOpt;
        const auto& mat = *s.material;

        float lhMin = -4.0f, lhMax = 3.0f;
        std::array<std::array<float, 256>, 3> hd256{};
        sampleCurves256(s.hd_curves, lhMin, lhMax, hd256);

        auto recvSens = canonicalDigitalReceiverSens(mat.polarity);
        std::array<float, 3> anchorLH{0.0f, 0.0f, 0.0f};
        float digitalGamma = 1.0f;
        computeDigitalAnchorAndGamma(mat, &s, d65, recvSens, 0.0f, anchorLH, digitalGamma);
        auto silverRecv = SpectralLUTCache::computeSilverReceiverAttenuation(mat, recvSens, d65, 0.0f);
        auto silverXyz  = SpectralLUTCache::computeSilverXYZAttenuation(mat, d65, 0.0f);
        std::array<float, 3> cineonAnchorLH{0.0f, 0.0f, 0.0f};
        float unusedCineonGamma = 1.0f;
        computeDigitalAnchorAndGamma(mat, &s, eqEnergy, telecine, 0.0f, cineonAnchorLH, unusedCineonGamma);
        auto cineonSilverRecv = SpectralLUTCache::computeSilverReceiverAttenuation(mat, telecine, eqEnergy, 0.0f);

        if (!first) os << ',';
        first = false;
        os << '"' << jsonEscape(s.id) << "\":{";
        os << "\"id\":\"" << jsonEscape(s.id) << "\",";
        os << "\"name\":\"" << jsonEscape(s.display_name) << "\",";
        os << "\"polarity\":" << (mat.polarity == FilmPolarity::Positive ? 1 : 0) << ',';
        os << "\"is_mono\":" << (mat.layout == DensityLayout::MonoSilver ? 1 : 0) << ',';
        os << "\"iso\":" << s.iso << ',';
        os << "\"ref_kelvin\":" << s.reference_illuminant_kelvin << ',';
        os << "\"gauge_w\":" << s.default_gauge_mm_w << ',';
        os << "\"gauge_h\":" << s.default_gauge_mm_h << ',';
        os << "\"d_max\":"; writeFloatArray(os, mat.nominal_dmax.data(), 3);
        os << ",\"midgrey_d\":"; writeFloatArray(os, mat.nominal_midgrey_d.data(), 3);
        os << ",\"callier_q\":"; writeFloatArray(os, mat.callier_q.data(), 4);
        os << ",\"base_mask\":"; writeFloatArray(os, mat.base_mask_spectrum.data(), kSpectralBands);
        os << ",\"unit_dyes\":[";
        for (int c = 0; c < 4; ++c) { if (c) os << ','; writeFloatArray(os, mat.unit_dyes[c].data(), kSpectralBands); }
        os << "],\"sens\":[";
        for (int c = 0; c < 3; ++c) { if (c) os << ','; writeFloatArray(os, s.spectral_sensitivities[c].data(), kSpectralBands); }
        os << "],\"hd_logh_min\":" << lhMin << ",\"hd_logh_max\":" << lhMax << ",\"hd_256\":[";
        for (int c = 0; c < 3; ++c) { if (c) os << ','; writeFloatArray(os, hd256[c].data(), 256); }
        os << "],\"dir_matrix\":"; writeFloatArray(os, s.dir_matrix_3x3.data(), 9);
        os << ",\"dir_kappa\":"; writeFloatArray(os, s.dir_release_kappa.data(), 3);
        os << ",\"dir_gamma\":"; writeFloatArray(os, s.dir_release_gamma.data(), 3);
        os << ",\"adjacency_mm\":" << s.adjacency_radius_mm;
        os << ",\"mtf_sigma_mm\":"; writeFloatArray(os, s.mtf_sigma_mm.data(), 3);
        os << ",\"halo_mm\":"; writeFloatArray(os, s.halo_components_mm.data(), s.halo_components_mm.size());
        os << ",\"halo_weights\":"; writeFloatArray(os, s.halo_weights.data(), s.halo_weights.size());
        os << ",\"halo_strength_rgb\":"; writeFloatArray(os, s.halo_strength_rgb.data(), 3);
        os << ",\"grain_rms_48um\":" << s.grain_rms_48um;
        os << ",\"grain_clump_mm\":" << s.grain_clump_radius_mm;
        os << ",\"grain_mottle_share\":" << s.grain_mottle_share;
        os << ",\"grain_mottle_ratio\":" << s.grain_mottle_radius_ratio;
        os << ",\"grain_luma_corr\":" << s.grain_luma_corr_share;
        os << ",\"grain_layer_weights\":"; writeFloatArray(os, s.grain_layer_weights.data(), 3);
        os << ",\"digital_anchor_log_h\":"; writeFloatArray(os, anchorLH.data(), 3);
        os << ",\"digital_gamma\":" << digitalGamma;
        os << ",\"silver_recv_attn\":"; writeFloatArray(os, silverRecv.data(), 3);
        os << ",\"silver_xyz_attn\":"; writeFloatArray(os, silverXyz.data(), 3);
        os << ",\"cineon_anchor_log_h\":"; writeFloatArray(os, cineonAnchorLH.data(), 3);
        os << ",\"cineon_silver_recv_attn\":"; writeFloatArray(os, cineonSilverRecv.data(), 3);
        os << '}';
    }

    os << "},\"prints\":{";
    auto printIds = pack.listTransmissionPrintIds();
    first = true;
    for (const auto& pid : printIds) {
        auto pOpt = pack.resolveTransmissionPrint(pid);
        if (!pOpt || !pOpt->material) continue;
        const auto& p = *pOpt;
        const auto& mat = *p.material;

        float lhMin = -1.5f, lhMax = 1.5f;
        std::array<std::array<float, 256>, 3> hd256{};
        sampleCurves256(p.hd_curves, lhMin, lhMax, hd256);

        if (!first) os << ',';
        first = false;
        os << '"' << jsonEscape(p.id) << "\":{";
        os << "\"id\":\"" << jsonEscape(p.id) << "\",";
        os << "\"name\":\"" << jsonEscape(p.display_name) << "\",";
        os << "\"d_max\":"; writeFloatArray(os, mat.nominal_dmax.data(), 3);
        os << ",\"midgrey_d\":"; writeFloatArray(os, mat.nominal_midgrey_d.data(), 3);
        os << ",\"has_lad_aim\":" << (p.has_lad_aim ? 1 : 0);
        os << ",\"timing_offset\":"; writeFloatArray(os, p.timing_offset_logh.data(), 3);
        os << ",\"base_mask\":"; writeFloatArray(os, mat.base_mask_spectrum.data(), kSpectralBands);
        os << ",\"unit_dyes\":[";
        for (int c = 0; c < 4; ++c) { if (c) os << ','; writeFloatArray(os, mat.unit_dyes[c].data(), kSpectralBands); }
        os << "],\"sens\":[";
        for (int c = 0; c < 3; ++c) { if (c) os << ','; writeFloatArray(os, p.spectral_sensitivities[c].data(), kSpectralBands); }
        os << "],\"hd_logh_min\":" << lhMin << ",\"hd_logh_max\":" << lhMax << ",\"hd_256\":[";
        for (int c = 0; c < 3; ++c) { if (c) os << ','; writeFloatArray(os, hd256[c].data(), 256); }
        os << "]}";
    }

    os << "},\"papers\":{";
    auto paperIds = pack.listReflectionPaperIds();
    first = true;
    for (const auto& pid : paperIds) {
        auto pOpt = pack.resolveReflectionPaper(pid);
        if (!pOpt || pOpt->components.empty()) continue;
        const auto& p = *pOpt;
        if (p.is_monochrome) continue;
        const auto& comp = p.components[0];
        if (comp.spectral_sensitivities.size() < 3 || comp.curves.size() < 3) continue;

        float lhMin = -2.5f, lhMax = 2.5f;
        std::array<std::array<float, 256>, 3> hd256{};
        samplePaperCurves256(comp.curves, lhMin, lhMax, hd256);

        float dMax[3] = {
            std::max(comp.curves[0].dMax(), 2.2f),
            std::max(comp.curves[1].dMax(), 2.2f),
            std::max(comp.curves[2].dMax(), 2.2f),
        };
        Spectrum81 baseMask{};
        for (size_t w = 0; w < kSpectralBands; ++w) {
            float r = std::clamp(p.substrate_reflectance[w], 1e-4f, 1.0f);
            baseMask[w] = -std::log10(r);
        }

        if (!first) os << ',';
        first = false;
        os << '"' << jsonEscape(p.id) << "\":{";
        os << "\"id\":\"" << jsonEscape(p.id) << "\",";
        os << "\"name\":\"" << jsonEscape(p.display_name) << "\",";
        os << "\"curves_are_status_a\":" << (p.curves_are_status_a ? 1 : 0);
        os << ",\"d_max\":"; writeFloatArray(os, dMax, 3);
        os << ",\"base_mask\":"; writeFloatArray(os, baseMask.data(), kSpectralBands);
        os << ",\"unit_dyes\":[";
        for (int c = 0; c < 3; ++c) { if (c) os << ','; writeFloatArray(os, p.unit_dyes[c].data(), kSpectralBands); }
        os << "],\"sens\":[";
        for (int c = 0; c < 3; ++c) { if (c) os << ','; writeFloatArray(os, comp.spectral_sensitivities[c].data(), kSpectralBands); }
        os << "],\"hd_logh_min\":" << lhMin << ",\"hd_logh_max\":" << lhMax << ",\"hd_256\":[";
        for (int c = 0; c < 3; ++c) { if (c) os << ','; writeFloatArray(os, hd256[c].data(), 256); }
        os << "]}";
    }
    os << "}}\n";
    os.flush();
    std::cout << "[export_web_catalog] Exported " << stockIds.size() << " stocks, "
              << printIds.size() << " prints, " << paperIds.size() << " papers -> " << argv[2] << "\n";
    return 0;
}
