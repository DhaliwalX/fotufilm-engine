// film-cli: Standalone GPU CLI & 4K Performance Benchmark for the Modular Film Simulation Engine.
// Supports both FilmSimulator and FilmScanner pipelines feeding all 5 output mediums
// (DirectView, DigitalOutput, TransmissionPrint 2383, ReflectionPaperColor RA-4, ReflectionPaperVC B&W),
// optional pre-gate FilmLens, optional post-display FilmFinishing, binary PPM/PFM I/O, and live 4K benchmarks.

#include "film/assets/json_value.hpp"
#include "film/assets/pack_loader.hpp"
#include "film/assets/reflectance_prior.hpp"
#include "film/assets/spectral.hpp"
#include "film/compute/backend.hpp"
#include "film/finishing/film_finishing.hpp"
#include "film/lens/film_lens.hpp"
#include "film/session/sessions.hpp"

#include <algorithm>
#include <array>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <iostream>
#include <sstream>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

namespace {

using namespace film::core;
using namespace film::assets;
using namespace film::compute;
using namespace film::graph;
using namespace film::print;
using namespace film::scanner;
using namespace film::lens;
using namespace film::finishing;
using namespace film::session;

constexpr uint32_t kMaxImageDim = 16384u;

constexpr std::array<std::array<float, 3>, 24> kCC24Rec2020 = {{
    {0.1558f, 0.0884f, 0.0593f}, {0.5177f, 0.3037f, 0.2233f}, {0.1494f, 0.2072f, 0.3360f}, {0.1112f, 0.1476f, 0.0680f},
    {0.2449f, 0.2143f, 0.4396f}, {0.2202f, 0.4910f, 0.4173f}, {0.6177f, 0.2255f, 0.0566f}, {0.0860f, 0.1066f, 0.3712f},
    {0.4601f, 0.1030f, 0.1173f}, {0.1055f, 0.0493f, 0.1460f}, {0.3694f, 0.4979f, 0.1049f}, {0.6808f, 0.3863f, 0.0672f},
    {0.0369f, 0.0510f, 0.2962f}, {0.1088f, 0.2963f, 0.0882f}, {0.3666f, 0.0528f, 0.0439f}, {0.7615f, 0.5919f, 0.0725f},
    {0.4227f, 0.1069f, 0.3075f}, {0.0642f, 0.2464f, 0.3910f}, {0.8962f, 0.8962f, 0.8962f}, {0.5838f, 0.5838f, 0.5838f},
    {0.3577f, 0.3577f, 0.3577f}, {0.1930f, 0.1930f, 0.1930f}, {0.0890f, 0.0890f, 0.0890f}, {0.0315f, 0.0315f, 0.0315f},
}};

float srgbToLinear(float c) noexcept {
    return (c <= 0.04045f) ? (c / 12.92f) : std::pow((c + 0.055f) / 1.055f, 2.4f);
}

std::array<float, 3> srgbLinToRec2020(float r, float g, float b) noexcept {
    return {
        0.6274040f * r + 0.3292820f * g + 0.0433136f * b,
        0.0690970f * r + 0.9195400f * g + 0.0113612f * b,
        0.0163916f * r + 0.0880132f * g + 0.8955950f * b,
    };
}

bool parseU32(std::string_view flag, const std::string& s, uint32_t minV, uint32_t maxV, uint32_t& out) {
    if (s.empty()) { std::cerr << "Error: Missing value for " << flag << "\n"; return false; }
    try {
        size_t pos = 0;
        long long v = std::stoll(s, &pos, 10);
        if (pos != s.size() || v < static_cast<long long>(minV) || v > static_cast<long long>(maxV)) {
            std::cerr << "Error: Invalid integer for " << flag << ": " << s
                      << " (expected " << minV << ".." << maxV << ")\n";
            return false;
        }
        out = static_cast<uint32_t>(v);
        return true;
    } catch (...) {
        std::cerr << "Error: Invalid integer for " << flag << ": " << s << "\n";
        return false;
    }
}

bool parseF32(std::string_view flag, const std::string& s, float& out) {
    if (s.empty()) { std::cerr << "Error: Missing value for " << flag << "\n"; return false; }
    try {
        size_t pos = 0;
        float v = std::stof(s, &pos);
        if (pos != s.size() || !std::isfinite(v)) {
            std::cerr << "Error: Invalid float for " << flag << ": " << s << "\n";
            return false;
        }
        out = v;
        return true;
    } catch (...) {
        std::cerr << "Error: Invalid float for " << flag << ": " << s << "\n";
        return false;
    }
}

bool parseBool01(std::string_view flag, const std::string& s, bool& out) {
    uint32_t v = 0;
    if (!parseU32(flag, s, 0u, 1u, v)) return false;
    out = (v != 0u);
    return true;
}

bool parseFloat3(std::string_view flag, const std::string& s, std::array<float, 3>& out) {
    std::array<float, 3> tmp{};
    size_t start = 0;
    for (int i = 0; i < 3; ++i) {
        size_t comma = (i < 2) ? s.find(',', start) : std::string::npos;
        if (i < 2 && comma == std::string::npos) {
            std::cerr << "Error: Expected 3 comma-separated floats for " << flag << ": " << s << "\n";
            return false;
        }
        std::string part = (comma == std::string::npos) ? s.substr(start) : s.substr(start, comma - start);
        if (!parseF32(flag, part, tmp[i])) return false;
        if (comma != std::string::npos) start = comma + 1;
    }
    out = tmp;
    return true;
}

// Compute linear Rec.2020 scene-light multipliers for sceneKelvin relative to stockRefKelvin,
// matching HostDeveloper+Vogel.swift `sceneLightGains(for:options:)`.
std::array<float, 3> sceneLightGainsForKelvin(float sceneKelvin, float stockRefKelvin) {
    auto specToLinRec2020 = [](float k) -> std::array<double, 3> {
        const auto spec = illuminantAtLocusNorm(std::clamp(k, 1000.0f, 25000.0f));
        const auto& xb = cieXBar();
        const auto& yb = cieYBar();
        const auto& zb = cieZBar();
        double X = 0.0, Y = 0.0, Z = 0.0;
        for (size_t i = 0; i < kSpectralBands; ++i) {
            const double s = static_cast<double>(spec[i]);
            X += s * static_cast<double>(xb[i]);
            Y += s * static_cast<double>(yb[i]);
            Z += s * static_cast<double>(zb[i]);
        }
        const double sum = X + Y + Z;
        const double cx = (sum > 1e-12) ? (X / sum) : 0.3127;
        const double cy = (sum > 1e-12) ? (Y / sum) : 0.3290;
        const double yv = 1.0;
        const double xv = cx / std::max(cy, 1e-9);
        const double zv = (1.0 - cx - cy) / std::max(cy, 1e-9);
        return {
             1.7166511880 * xv - 0.3556707838 * yv - 0.2533662814 * zv,
            -0.6666843518 * xv + 1.6164812366 * yv + 0.0157685458 * zv,
             0.0176398574 * xv - 0.0427706133 * yv + 0.9421031212 * zv
        };
    };
    const auto src = specToLinRec2020(sceneKelvin);
    const auto ref = specToLinRec2020(stockRefKelvin);
    return {
        static_cast<float>(src[0] / std::max(ref[0], 1e-6)),
        static_cast<float>(src[1] / std::max(ref[1], 1e-6)),
        static_cast<float>(src[2] / std::max(ref[2], 1e-6))
    };
}

bool loadPPMorPFM(const std::string& path, bool linear_input, uint32_t& out_w, uint32_t& out_h, std::vector<float>& out_rgba) {
    std::ifstream f(path, std::ios::binary);
    if (!f) return false;
    f.seekg(0, std::ios::end);
    std::streamoff fileSize = f.tellg();
    if (fileSize <= 0) return false;
    f.seekg(0, std::ios::beg);

    std::string magic;
    f >> magic;
    if (magic != "P6" && magic != "PF") return false;

    auto skipComments = [&]() {
        while (f >> std::ws && f.peek() == '#') {
            std::string dummy;
            std::getline(f, dummy);
        }
    };

    long long w = 0, h = 0;
    skipComments(); f >> w;
    skipComments(); f >> h;
    if (!f || w <= 0 || h <= 0 || w > kMaxImageDim || h > kMaxImageDim) return false;

    const uint64_t nPix = static_cast<uint64_t>(w) * static_cast<uint64_t>(h);

    if (magic == "PF") {
        float scale = 0.0f;
        skipComments(); f >> scale;
        int ws = f.get();
        if (ws == '\r' && f.peek() == '\n') f.get();
        if (!f || scale == 0.0f || !std::isfinite(scale)) return false;

        std::streamoff payloadPos = f.tellg();
        uint64_t expectedBytes = nPix * 3ull * sizeof(float);
        if (payloadPos < 0 || static_cast<uint64_t>(fileSize - payloadPos) < expectedBytes) return false;

        out_w = static_cast<uint32_t>(w);
        out_h = static_cast<uint32_t>(h);
        std::vector<float> raw(static_cast<size_t>(nPix * 3ull));
        if (!f.read(reinterpret_cast<char*>(raw.data()), static_cast<std::streamsize>(expectedBytes))) return false;
        const bool bigEndian = (scale > 0.0f);
        out_rgba.resize(static_cast<size_t>(nPix * 4ull));
        for (uint32_t y = 0; y < out_h; ++y) {
            uint32_t srcY = out_h - 1u - y; // PFM is bottom-up
            for (uint32_t x = 0; x < out_w; ++x) {
                size_t si = (static_cast<size_t>(srcY) * out_w + x) * 3;
                size_t di = (static_cast<size_t>(y)    * out_w + x) * 4;
                auto loadF = [&](float v) {
                    if (!bigEndian) return v;
                    uint32_t u = 0;
                    std::memcpy(&u, &v, 4);
                    u = ((u & 0xFFu) << 24) | ((u & 0xFF00u) << 8) | ((u & 0xFF0000u) >> 8) | ((u & 0xFF000000u) >> 24);
                    float out = 0.0f;
                    std::memcpy(&out, &u, 4);
                    return out;
                };
                out_rgba[di + 0] = std::max(loadF(raw[si + 0]), 0.0f);
                out_rgba[di + 1] = std::max(loadF(raw[si + 1]), 0.0f);
                out_rgba[di + 2] = std::max(loadF(raw[si + 2]), 0.0f);
                out_rgba[di + 3] = 1.0f;
            }
        }
        return true;
    }

    int maxv = 0;
    skipComments(); f >> maxv;
    int ws = f.get();
    if (ws == '\r' && f.peek() == '\n') f.get();
    if (!f || (maxv != 255 && maxv != 65535)) return false;

    std::streamoff payloadPos = f.tellg();
    uint64_t bytesPerPix = (maxv == 255) ? 3ull : 6ull;
    uint64_t expectedBytes = nPix * bytesPerPix;
    // Validate remaining payload size on disk BEFORE allocating pixel buffers!
    if (payloadPos < 0 || static_cast<uint64_t>(fileSize - payloadPos) < expectedBytes) return false;

    out_w = static_cast<uint32_t>(w);
    out_h = static_cast<uint32_t>(h);
    std::vector<uint8_t> raw(static_cast<size_t>(expectedBytes));
    if (!f.read(reinterpret_cast<char*>(raw.data()), static_cast<std::streamsize>(expectedBytes))) return false;

    out_rgba.resize(static_cast<size_t>(nPix * 4ull));
    if (maxv == 255) {
        for (size_t i = 0; i < static_cast<size_t>(nPix); ++i) {
            float r = raw[i * 3 + 0] / 255.0f;
            float g = raw[i * 3 + 1] / 255.0f;
            float b = raw[i * 3 + 2] / 255.0f;
            if (!linear_input) {
                auto rec = srgbLinToRec2020(srgbToLinear(r), srgbToLinear(g), srgbToLinear(b));
                r = rec[0]; g = rec[1]; b = rec[2];
            }
            out_rgba[i * 4 + 0] = r;
            out_rgba[i * 4 + 1] = g;
            out_rgba[i * 4 + 2] = b;
            out_rgba[i * 4 + 3] = 1.0f;
        }
    } else {
        for (size_t i = 0; i < static_cast<size_t>(nPix); ++i) {
            auto u16 = [&](size_t off) {
                return static_cast<float>((uint16_t(raw[off]) << 8) | uint16_t(raw[off + 1])) / 65535.0f;
            };
            float r = u16(i * 6 + 0), g = u16(i * 6 + 2), b = u16(i * 6 + 4);
            if (!linear_input) {
                auto rec = srgbLinToRec2020(srgbToLinear(r), srgbToLinear(g), srgbToLinear(b));
                r = rec[0]; g = rec[1]; b = rec[2];
            }
            out_rgba[i * 4 + 0] = r;
            out_rgba[i * 4 + 1] = g;
            out_rgba[i * 4 + 2] = b;
            out_rgba[i * 4 + 3] = 1.0f;
        }
    }
    return true;
}

// A light leak block (ff_light_leak_t / LightLeakParamsGPU) as text: 108 whitespace-separated values in
// the block's order (or the first 104, leaving the window as the whole frame), the four mode values as
// integers, optionally after the word "block"; '#' starts a comment line. The Swift model writes it:
// LightLeak.vogelBlock (FotufilmCore).
bool loadLightLeak(const std::string& path, LightLeakParamsGPU& out) {
    std::ifstream f(path);
    if (!f) return false;
    std::vector<std::string> tokens;
    std::string line;
    while (std::getline(f, line)) {
        if (line.empty() || line[0] == '#') continue;
        std::istringstream in(line);
        std::string tok;
        while (in >> tok) {
            if (tokens.empty() && tok == "block") continue;
            tokens.push_back(tok);
        }
    }
    if (tokens.size() != 104u && tokens.size() != 108u) return false;
    float* fl = reinterpret_cast<float*>(&out);
    for (size_t i = 0; i < tokens.size(); ++i) {
        try {
            size_t pos = 0;
            if (i >= 16u && i < 20u) {
                const unsigned long v = std::stoul(tokens[i], &pos, 10);
                const uint32_t u = static_cast<uint32_t>(v);
                std::memcpy(fl + i, &u, sizeof(u));
            } else {
                fl[i] = std::stof(tokens[i], &pos);
            }
            if (pos != tokens[i].size()) return false;
        } catch (...) {
            return false;
        }
    }
    return true;
}

bool writePPM8(const std::string& path, uint32_t w, uint32_t h, const std::vector<uint8_t>& rgba) {
    std::ofstream f(path, std::ios::binary);
    if (!f) return false;
    f << "P6\n" << w << " " << h << "\n255\n";
    std::vector<uint8_t> rgb(static_cast<size_t>(w) * h * 3);
    for (size_t i = 0; i < static_cast<size_t>(w) * h; ++i) {
        rgb[i * 3 + 0] = rgba[i * 4 + 0];
        rgb[i * 3 + 1] = rgba[i * 4 + 1];
        rgb[i * 3 + 2] = rgba[i * 4 + 2];
    }
    f.write(reinterpret_cast<const char*>(rgb.data()), static_cast<std::streamsize>(rgb.size()));
    return f.good();
}

std::vector<float> makeChartPixels(std::string_view chartKind, uint32_t w, uint32_t h) {
    std::vector<float> pix(static_cast<size_t>(w) * h * 4, 1.0f);
    if (chartKind == "ramp") {
        for (uint32_t y = 0; y < h; ++y) {
            for (uint32_t x = 0; x < w; ++x) {
                double ev = -4.0 + 6.0 * (static_cast<double>(x) / std::max(w - 1u, 1u));
                float v = static_cast<float>(0.18 * std::pow(2.0, ev));
                size_t o = (static_cast<size_t>(y) * w + x) * 4;
                pix[o + 0] = v; pix[o + 1] = v; pix[o + 2] = v; pix[o + 3] = 1.0f;
            }
        }
    } else {
        for (uint32_t y = 0; y < h; ++y) {
            uint32_t row = std::min(3u, (y * 4u) / std::max(h, 1u));
            for (uint32_t x = 0; x < w; ++x) {
                uint32_t col = std::min(5u, (x * 6u) / std::max(w, 1u));
                const auto& rgb = kCC24Rec2020[row * 6 + col];
                size_t o = (static_cast<size_t>(y) * w + x) * 4;
                pix[o + 0] = rgb[0]; pix[o + 1] = rgb[1]; pix[o + 2] = rgb[2]; pix[o + 3] = 1.0f;
            }
        }
    }
    return pix;
}

void printUsage() {
    std::cout << "film-cli — Vogel GPU Film Simulation & Scanning Engine\n\n"
              << "Usage:\n"
              << "  film-cli --pack <file.ffpack> --shaders <dir> [options]\n\n"
              << "Modes & I/O:\n"
              << "  --list-assets                    List mounted stocks, papers, and print stocks\n"
              << "  --mode simulate|scan|bench       Pipeline mode (default: simulate)\n"
              << "  --input <in.ppm|in.pfm>          Binary PPM (8/16-bit sRGB or --linear-input) or PFM (float32 linear)\n"
              << "  --chart colorchecker|ramp        Synthetic linear Rec.2020 test chart\n"
              << "  --width <W> --height <H>         Chart or benchmark dimensions (1..16384, default: 1920x1080)\n"
              << "  --output <out.ppm>               Output 8-bit PPM path\n"
              << "  --bench-frames <N>               Steady-state frames for --mode bench (1..10000, default: 30)\n\n"
              << "Film & Medium Options:\n"
              << "  --stock <id>                     Film stock (default: vision500t)\n"
              << "  --stock-json <file.json>         Register a film stock from a stock JSON document at run time\n"
              << "                                   (repeatable; --stock defaults to the last one registered)\n"
              << "  --stock-json-id <id>             Register the preceding --stock-json under this id instead of its own\n"
              << "  --push <stops>                   Development push/pull stops (default: 0)\n"
              << "  --medium direct|digital|print|ra4|vc|lab-scan|telecine (default: print)\n"
              << "  --print <id>                     Print/paper recipe (default: vision2383 / ra4_color_paper)\n"
              << "  --emulsion-glow <0..2>           Multiple of the stock's emulsion scatter, 0 disables (default: 1)\n"
              << "  --film-softness <0..2>           Multiple of the stock's own emulsion blur, 0 disables (default: 1)\n"
              << "  --output-softness <0..4>         Multiple of the output medium's own blur, 0 disables (default: 1)\n"
              << "  --lens-preset none|modern35|classic35|vintage  Optional 35mm taking-lens optics (default: none)\n"
              << "  --lens-mtf-mm <f>                Taking-lens MTF blur sigma in film-plane mm (default: 0)\n"
              << "  --lens-glare <f>                 Taking-lens local highlight glare strength [0..0.5] (default: 0)\n"
              << "  --lens-glare-mm <f>              Taking-lens local glare radius in film-plane mm (default: 0.22)\n"
              << "  --exposure <ev>                  Upstream exposure EV (default: 0)\n"
              << "  --scene-kelvin <1000..25000>     Scene illuminant Kelvin (default: stock native reference)\n"
              << "  --print-ev <ev>                  Downstream print/output exposure EV (default: 0)\n"
              << "  --printer-lights <r,g,b>         Cinema printer points (0..50, default: 25,25,25)\n"
              << "  --screen-cmy <c,m,y>             Digital output CMY balance in stops (default: 0,0,0)\n"
              << "  --auto-expose                    Solve output exposure on canonical proxy FilmStats\n"
              << "  --grain 0|1 --halation 0|1 --mtf 0|1 --dir 0|1\n"
              << "  --grain-softness <0..3>          Optical scanner/enlarger grain softness (default: 1.0)\n"
              << "  --grain-colour <0..1>            Chromatic grain independence (default: 1.0)\n"
              << "  --grain-scale <0..3>             Grain strength multiplier (default: 1.0)\n"
              << "  --grain-size <0.25..4>           Grain magnification multiplier (default: 1.0)\n"
              << "  --gate-w <mm> --gate-h <mm>      Physical film gate dimensions in mm (0 = stock default)\n"
              << "  --seed <u32>                     Deterministic grain seed (default: 42)\n"
              << "  --bleach <0..1>                  Bleach-bypass retained silver (default: 0)\n"
              << "  --filter none|85b|80a|25a|8y|11g Pre-gate FilmLens Wratten filter\n"
              << "  --bloom <0..1>                   Pre-gate Pro-Mist diffusion strength\n"
              << "  --surface glossy|lustre|matte    Post-display FilmFinishing surface\n"
              << "  --border <0..0.25>               Darkroom easel border fraction\n"
              << "  --gamut srgb|p3|rec2020          Display gamut (default: srgb)\n"
              << "  --leak <block.txt>               Light leak: the 108 (or 104) values of ff_light_leak_t (LightLeak.vogelBlock)\n"
              << "  --leak-scale <k>                 Multiply the leak's weights by k (2 = one stop more; default: 1)\n"
              << "  --prior <file.coeff>             Load RPR3 or RPR1 reflectance prior table\n"
              << "  --camera-ssf <profile.json>      Load measured 81-band camera SSF JSON for Tier 1B Bayesian upsampling\n"
              << "  --capture-kelvin <K>             Capture illuminant CCT in Kelvin for Tier 1B (default: stock reference)\n"
              << "  --camera-linear                  Treat input PFM/PPM as white-balanced camera-linear RGB (Tier 1B Mode 1)\n"
              << "  --camera-matrix <m0,...,m8>      Optional 3x3 row-major camera->Rec.2020 matrix for Tier 1B Mode 2\n"
              << "  --match-wb 0|1                   Match scene illuminant to stock reference (default: 0 = D65)\n"
              << "  --print-tone 0|1|3               Print tone mode: 0=off, 1=global, 3=fixed (default: 0)\n"
              << "  --print-rolloff log|sqrt|asinh|c2sqrt|rational  Optical print roll-off curve (default: log)\n"
              << "  --delivery-intent legacy|sdr|hdr Display delivery intent (default: sdr when --print-tone != 0)\n"
              << "  --shadow-detail <0..1>           Print shadow detail opening (default: 0)\n"
              << "  --highlight-detail <0..1>        Print highlight detail roll-off (default: 0)\n";
}

bool loadCameraSsfJson(const std::string& path, std::array<Spectrum81, 3>& out_ssf) {
    std::ifstream ifs(path);
    if (!ifs) return false;
    std::ostringstream ss;
    ss << ifs.rdbuf();
    JsonValue root;
    std::string err;
    if (!JsonValue::parse(ss.str(), root, err)) return false;
    const JsonValue* sd = root.find("spectral_data");
    if (!sd) return false;
    const JsonValue* data = sd->find("data");
    if (!data) return false;
    const JsonValue* mainNode = data->find("main");
    if (!mainNode) return false;
    for (size_t i = 0; i < kSpectralBands; ++i) {
        const std::string key = std::to_string(380u + 5u * i);
        const JsonValue* arr = mainNode->find(key);
        if (!arr || !arr->isArray() || arr->array().size() < 3) return false;
        for (int c = 0; c < 3; ++c) {
            out_ssf[c][i] = std::max(static_cast<float>(arr->array()[c].number()), 0.0f);
        }
    }
    return true;
}

} // namespace

int main(int argc, char** argv) {
    std::string packPath, shaderDir, inputPath, outputPath;
    std::string mode = "simulate";
#if defined(__APPLE__)
    std::string backend = "metal";
#else
    std::string backend = "vulkan";
#endif
    std::string chartKind = "colorchecker";
    bool listAssets = false;
    bool linearInput = false;
    bool stockChosen = false;
    std::vector<std::pair<std::string, std::string>> stockJsons; // (path, id override)
    uint32_t width = 1920, height = 1080;
    uint32_t benchFrames = 30;
    std::string leakPath;
    float leakScale = 1.0f;
    std::string priorPath;
    std::string cameraSsfPath;
    std::string cameraMatrixStr;
    float captureKelvin = 0.0f;
    bool cameraLinear = false;
    float sceneKelvin = 0.0f; // >0 => apply illuminant mismatch relative to stock's reference_illuminant_kelvin
    bool deliveryIntentExplicit = false;

    UnifiedGraphConfig cfg{};
    cfg.simulate.stock_id            = "vision500t";
    cfg.medium                       = SessionMediumKind::TransmissionPrint;
    cfg.transmission_print.print_id  = "vision2383";
    cfg.display.gamut                = DisplayGamut::SRGB;
    cfg.display.transfer             = DisplayTransfer::SRGB;

    for (int i = 1; i < argc; ++i) {
        std::string_view a = argv[i];
        auto requireVal = [&](std::string& out) -> bool {
            if (i + 1 >= argc) {
                std::cerr << "Error: Missing value for argument " << a << "\n";
                return false;
            }
            out = argv[++i];
            return true;
        };
        std::string val;
        if (a == "--help" || a == "-h") { printUsage(); return 0; }
        else if (a == "--pack")         { if (!requireVal(packPath)) return 2; }
        else if (a == "--shaders")      { if (!requireVal(shaderDir)) return 2; }
        else if (a == "--backend") {
            if (!requireVal(backend)) return 2;
            if (backend != "metal" && backend != "vulkan") { std::cerr << "Error: Invalid --backend: " << backend << "\n"; return 2; }
        }
        else if (a == "--list-assets")  listAssets = true;
        else if (a == "--mode") {
            if (!requireVal(mode)) return 2;
            if (mode != "simulate" && mode != "scan" && mode != "bench") {
                std::cerr << "Error: Invalid --mode: " << mode << "\n"; return 2;
            }
        } else if (a == "--input")      { if (!requireVal(inputPath)) return 2; }
        else if (a == "--linear-input") linearInput = true;
        else if (a == "--chart") {
            if (!requireVal(chartKind)) return 2;
            if (chartKind != "colorchecker" && chartKind != "ramp") {
                std::cerr << "Error: Invalid --chart: " << chartKind << "\n"; return 2;
            }
        } else if (a == "--width") {
            if (!requireVal(val) || !parseU32(a, val, 1u, kMaxImageDim, width)) return 2;
        } else if (a == "--height") {
            if (!requireVal(val) || !parseU32(a, val, 1u, kMaxImageDim, height)) return 2;
        } else if (a == "--output")     { if (!requireVal(outputPath)) return 2; }
        else if (a == "--bench-frames") {
            if (!requireVal(val) || !parseU32(a, val, 1u, 10000u, benchFrames)) return 2;
        } else if (a == "--stock") {
            if (!requireVal(cfg.simulate.stock_id)) return 2;
            cfg.scanner.target_stock_id = cfg.simulate.stock_id;
            stockChosen = true;
        } else if (a == "--stock-json") {
            if (!requireVal(val)) return 2;
            stockJsons.emplace_back(val, std::string());
        } else if (a == "--stock-json-id") {
            if (!requireVal(val)) return 2;
            if (stockJsons.empty()) {
                std::cerr << "Error: --stock-json-id must follow a --stock-json\n"; return 2;
            }
            stockJsons.back().second = val;
        } else if (a == "--push") {
            if (!requireVal(val) || !parseF32(a, val, cfg.simulate.push_pull_stops)) return 2;
        } else if (a == "--exposure") {
            if (!requireVal(val) || !parseF32(a, val, cfg.simulate.exposure_ev)) return 2;
        } else if (a == "--scene-kelvin") {
            if (!requireVal(val) || !parseF32(a, val, sceneKelvin)) return 2;
            if (sceneKelvin < 1000.0f || sceneKelvin > 25000.0f) {
                std::cerr << "Error: --scene-kelvin must be in [1000..25000]\n"; return 2;
            }
        } else if (a == "--print-ev") {
            float v = 0.0f;
            if (!requireVal(val) || !parseF32(a, val, v)) return 2;
            cfg.transmission_print.print_exposure_ev = v;
            cfg.paper_color.exposure_ev = v;
            cfg.digital_output.exposure_ev = v;
            cfg.direct_view.exposure_gain_ev = v;
        } else if (a == "--printer-lights") {
            if (!requireVal(val) || !parseFloat3(a, val, cfg.transmission_print.printer_lights_rgb)) return 2;
        } else if (a == "--screen-cmy") {
            if (!requireVal(val) || !parseFloat3(a, val, cfg.digital_output.cmy_balance_stops)) return 2;
        } else if (a == "--auto-expose") {
            cfg.auto_expose = true;
        } else if (a == "--grain") {
            if (!requireVal(val) || !parseBool01(a, val, cfg.simulate.enable_grain)) return 2;
        } else if (a == "--grain-softness") {
            if (!requireVal(val) || !parseF32(a, val, cfg.simulate.grain_softness)) return 2;
        } else if (a == "--grain-colour") {
            if (!requireVal(val) || !parseF32(a, val, cfg.simulate.grain_colour_scale)) return 2;
        } else if (a == "--grain-scale") {
            if (!requireVal(val) || !parseF32(a, val, cfg.simulate.grain_scale)) return 2;
        } else if (a == "--grain-size") {
            if (!requireVal(val) || !parseF32(a, val, cfg.simulate.grain_size_scale)) return 2;
        } else if (a == "--gate-w") {
            if (!requireVal(val) || !parseF32(a, val, cfg.simulate.gate_width_mm)) return 2;
        } else if (a == "--gate-h") {
            if (!requireVal(val) || !parseF32(a, val, cfg.simulate.gate_height_mm)) return 2;
        } else if (a == "--seed") {
            if (!requireVal(val) || !parseU32(a, val, 0u, 0xFFFFFFFFu, cfg.simulate.frame_seed)) return 2;
        } else if (a == "--halation") {
            if (!requireVal(val) || !parseBool01(a, val, cfg.simulate.enable_halation)) return 2;
        } else if (a == "--mtf") {
            if (!requireVal(val) || !parseBool01(a, val, cfg.simulate.enable_mtf)) return 2;
        } else if (a == "--dir") {
            if (!requireVal(val) || !parseBool01(a, val, cfg.simulate.enable_dir)) return 2;
        } else if (a == "--bleach") {
            if (!requireVal(val) || !parseF32(a, val, cfg.simulate.bleach_bypass)) return 2;
        } else if (a == "--bloom") {
            if (!requireVal(val) || !parseF32(a, val, cfg.lens.bloom_strength)) return 2;
        } else if (a == "--lens-preset") {
            if (!requireVal(val)) return 2;
            if (val == "none")           applyLensOpticsPreset(cfg.lens, LensOpticsPreset::None);
            else if (val == "modern35")  applyLensOpticsPreset(cfg.lens, LensOpticsPreset::Modern35mm);
            else if (val == "classic35") applyLensOpticsPreset(cfg.lens, LensOpticsPreset::Classic35mm);
            else if (val == "vintage")   applyLensOpticsPreset(cfg.lens, LensOpticsPreset::VintageSoft);
            else { std::cerr << "Error: Invalid --lens-preset: " << val << "\n"; return 2; }
        } else if (a == "--emulsion-glow") {
            if (!requireVal(val) || !parseF32(a, val, cfg.simulate.emulsion_glow_scale)) return 2;
        } else if (a == "--film-softness") {
            if (!requireVal(val) || !parseF32(a, val, cfg.simulate.film_softness_scale)) return 2;
        } else if (a == "--output-softness") {
            float scale = 1.0f;
            if (!requireVal(val) || !parseF32(a, val, scale)) return 2;
            const float soft = mediumMtfSettingForScale(scale);
            cfg.transmission_print.print_mtf_sigma_mm = soft;
            cfg.paper_color.paper_mtf_sigma_mm        = soft;
            cfg.paper_vc.paper_mtf_sigma_mm           = soft;
            cfg.scan_print.scan_mtf_sigma_mm          = soft;
            cfg.digital_output.cineon_mtf_sigma_mm    = soft;
        } else if (a == "--lens-mtf-mm") {
            if (!requireVal(val) || !parseF32(a, val, cfg.lens.lens_mtf_sigma_mm)) return 2;
        } else if (a == "--lens-glare") {
            if (!requireVal(val) || !parseF32(a, val, cfg.lens.lens_glare_strength)) return 2;
        } else if (a == "--lens-glare-mm") {
            if (!requireVal(val) || !parseF32(a, val, cfg.lens.lens_glare_sigma_mm)) return 2;
        } else if (a == "--border") {
            if (!requireVal(val) || !parseF32(a, val, cfg.finishing.border_fraction)) return 2;
        } else if (a == "--medium") {
            if (!requireVal(val)) return 2;
            if (val == "direct")         cfg.medium = SessionMediumKind::DirectView;
            else if (val == "digital")   cfg.medium = SessionMediumKind::DigitalOutput;
            else if (val == "print")     cfg.medium = SessionMediumKind::TransmissionPrint;
            else if (val == "ra4")       cfg.medium = SessionMediumKind::ReflectionPaperColor;
            else if (val == "vc")        cfg.medium = SessionMediumKind::ReflectionPaperVC;
            else if (val == "lab-scan")  cfg.medium = SessionMediumKind::LabScan;
            else if (val == "telecine")  cfg.medium = SessionMediumKind::Telecine;
            else { std::cerr << "Error: Invalid --medium: " << val << "\n"; return 2; }
        } else if (a == "--print") {
            if (!requireVal(val)) return 2;
            cfg.transmission_print.print_id = val;
            cfg.paper_color.paper_id = val;
            cfg.paper_vc.paper_id = val;
        } else if (a == "--filter") {
            if (!requireVal(val)) return 2;
            if (val == "none")     cfg.lens.filter_preset = WrattenFilterPreset::None;
            else if (val == "85b") cfg.lens.filter_preset = WrattenFilterPreset::Wratten85B;
            else if (val == "80a") cfg.lens.filter_preset = WrattenFilterPreset::Wratten80A;
            else if (val == "25a") cfg.lens.filter_preset = WrattenFilterPreset::Wratten25Red;
            else if (val == "8y")  cfg.lens.filter_preset = WrattenFilterPreset::Wratten8Yellow;
            else if (val == "11g") cfg.lens.filter_preset = WrattenFilterPreset::Wratten11Green;
            else { std::cerr << "Error: Invalid --filter: " << val << "\n"; return 2; }
        } else if (a == "--surface") {
            if (!requireVal(val)) return 2;
            if (val == "glossy")      cfg.finishing.surface = PaperSurfaceFinish::Glossy;
            else if (val == "lustre") cfg.finishing.surface = PaperSurfaceFinish::Lustre;
            else if (val == "matte")  cfg.finishing.surface = PaperSurfaceFinish::MatteRag;
            else { std::cerr << "Error: Invalid --surface: " << val << "\n"; return 2; }
        } else if (a == "--leak") {
            if (!requireVal(leakPath)) return 2;
        } else if (a == "--leak-scale") {
            if (!requireVal(val) || !parseF32(a, val, leakScale) || leakScale < 0.0f) return 2;
        } else if (a == "--prior") {
            if (!requireVal(priorPath)) return 2;
        } else if (a == "--camera-ssf") {
            if (!requireVal(cameraSsfPath)) return 2;
        } else if (a == "--capture-kelvin") {
            if (!requireVal(val) || !parseF32(a, val, captureKelvin) || captureKelvin < 1000.0f) return 2;
        } else if (a == "--camera-linear") {
            cameraLinear = true;
        } else if (a == "--camera-matrix") {
            if (!requireVal(cameraMatrixStr)) return 2;
        } else if (a == "--match-wb") {
            if (!requireVal(val) || !parseBool01(a, val, cfg.simulate.match_working_white_balance)) return 2;
        } else if (a == "--print-tone") {
            if (!requireVal(val)) return 2;
            if (val == "0" || val == "off")         cfg.print_tone.mode = PrintToneMode::Off;
            else if (val == "1" || val == "global") cfg.print_tone.mode = PrintToneMode::Global;
            else if (val == "3" || val == "fixed")  cfg.print_tone.mode = PrintToneMode::Fixed;
            else { std::cerr << "Error: Invalid --print-tone: " << val << " (expected 0|1|3|off|global|fixed)\n"; return 2; }
            if (!deliveryIntentExplicit && cfg.print_tone.mode != PrintToneMode::Off) {
                cfg.display.delivery_intent = DisplayDeliveryIntent::SDRBounded;
            }
        } else if (a == "--print-rolloff") {
            if (!requireVal(val)) return 2;
            if (val == "log")           cfg.print_tone.rolloff_mode = PrintRolloffMode::Log;
            else if (val == "sqrt")     cfg.print_tone.rolloff_mode = PrintRolloffMode::Sqrt;
            else if (val == "asinh")    cfg.print_tone.rolloff_mode = PrintRolloffMode::Asinh;
            else if (val == "c2sqrt")   cfg.print_tone.rolloff_mode = PrintRolloffMode::C2Sqrt;
            else if (val == "rational") cfg.print_tone.rolloff_mode = PrintRolloffMode::Rational;
            else { std::cerr << "Error: Invalid --print-rolloff: " << val << "\n"; return 2; }
        } else if (a == "--delivery-intent") {
            if (!requireVal(val)) return 2;
            deliveryIntentExplicit = true;
            if (val == "legacy")     cfg.display.delivery_intent = DisplayDeliveryIntent::Legacy;
            else if (val == "sdr")   cfg.display.delivery_intent = DisplayDeliveryIntent::SDRBounded;
            else if (val == "hdr")   cfg.display.delivery_intent = DisplayDeliveryIntent::HDR;
            else { std::cerr << "Error: Invalid --delivery-intent: " << val << "\n"; return 2; }
        } else if (a == "--shadow-detail") {
            float v = 0.0f;
            if (!requireVal(val) || !parseF32(a, val, v)) return 2;
            cfg.transmission_print.shadow_detail = v;
            cfg.paper_color.shadow_detail        = v;
            cfg.digital_output.shadow_detail     = v;
        } else if (a == "--highlight-detail") {
            float v = 0.0f;
            if (!requireVal(val) || !parseF32(a, val, v)) return 2;
            cfg.transmission_print.highlight_detail = v;
            cfg.paper_color.highlight_detail        = v;
            cfg.digital_output.highlight_detail     = v;
        } else if (a == "--gamut") {
            if (!requireVal(val)) return 2;
            if (val == "srgb")         cfg.display.gamut = DisplayGamut::SRGB;
            else if (val == "p3")      cfg.display.gamut = DisplayGamut::DisplayP3;
            else if (val == "rec2020") cfg.display.gamut = DisplayGamut::Rec2020;
            else { std::cerr << "Error: Invalid --gamut: " << val << "\n"; return 2; }
        } else {
            std::cerr << "Error: Unknown argument: " << a << "\n";
            return 2;
        }
    }

    if (!leakPath.empty()) {
        LightLeakParamsGPU leak{};
        if (!loadLightLeak(leakPath, leak)) {
            std::cerr << "Error: --leak expects 108 or 104 values (ff_light_leak_t): " << leakPath << "\n";
            return 2;
        }
        for (float& w : leak.weights) w *= leakScale;
        bool active = false;
        std::string err;
        if (!validateLightLeak(leak, active, err)) {
            std::cerr << "Error: --leak: " << err << "\n";
            return 2;
        }
        if (active) cfg.simulate.light_leak = leak;
    }

    if (packPath.empty() || (!listAssets && shaderDir.empty())) {
        printUsage();
        return 2;
    }

    auto pack = AssetPackView::loadFile(packPath);
    if (!pack) {
        std::cerr << "Error: Failed to load/verify AssetPack: " << packPath << "\n";
        return 2;
    }
    for (const auto& [jsonPath, idOverride] : stockJsons) {
        std::ifstream jf(jsonPath, std::ios::binary);
        if (!jf) {
            std::cerr << "Error: Cannot read stock JSON: " << jsonPath << "\n";
            return 2;
        }
        std::ostringstream text;
        text << jf.rdbuf();
        const auto t0 = std::chrono::steady_clock::now();
        const auto added = pack->addFilmStockJson(text.str(), idOverride);
        const double addMs = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t0).count();
        for (const auto& w : added.warnings) std::cerr << "Warning: " << jsonPath << ": " << w << "\n";
        if (!added.ok) {
            std::cerr << "Error: " << jsonPath << ": " << added.error << "\n";
            return 2;
        }
        std::cout << "Registered run-time stock '" << added.stock_id << "' from " << jsonPath << " ("
                  << addMs << " ms)\n";
        if (!stockChosen) {
            cfg.simulate.stock_id = added.stock_id;
            cfg.scanner.target_stock_id = added.stock_id;
        }
    }
    if (listAssets) {
        auto stocks = pack->listFilmStockIds();
        auto runtimeStocks = pack->listRuntimeFilmStockIds();
        auto prints = pack->listTransmissionPrintIds();
        auto papers = pack->listReflectionPaperIds();
        std::cout << "Film stocks (" << stocks.size() << "): ";
        for (const auto& id : stocks) std::cout << id << " ";
        if (!runtimeStocks.empty()) {
            std::cout << "\nRun-time film stocks (" << runtimeStocks.size() << "): ";
            for (const auto& id : runtimeStocks) std::cout << id << " ";
        }
        std::cout << "\nTransmission prints (" << prints.size() << "): ";
        for (const auto& id : prints) std::cout << id << " ";
        std::cout << "\nReflection papers (" << papers.size() << "): ";
        for (const auto& id : papers) std::cout << id << " ";
        std::cout << "\n";
        return 0;
    }

    if (sceneKelvin > 0.0f) {
        auto sRef = pack->resolveFilmStock(cfg.simulate.stock_id, 0.0f);
        const float refK = (sRef && std::isfinite(sRef->reference_illuminant_kelvin) && sRef->reference_illuminant_kelvin > 0.0f)
            ? sRef->reference_illuminant_kelvin : 5500.0f;
        cfg.simulate.wb_gains = sceneLightGainsForKelvin(sceneKelvin, refK);
    }

    if (std::abs(cfg.simulate.push_pull_stops) > 1e-4f) {
        auto s0 = pack->resolveFilmStock(cfg.simulate.stock_id, 0.0f);
        auto sp = pack->resolveFilmStock(cfg.simulate.stock_id, cfg.simulate.push_pull_stops);
        if (s0 && sp && s0->material && sp->material) {
            float maxCurveDiff = 0.0f;
            for (int c = 0; c < 3; ++c) {
                for (float lh : {-1.2f, -0.6f, 0.0f, 0.6f, 1.2f}) {
                    maxCurveDiff = std::max(maxCurveDiff,
                        std::abs(s0->hd_curves[c].evaluate(lh) - sp->hd_curves[c].evaluate(lh)));
                }
            }
            if (maxCurveDiff < 1e-4f) {
                std::cerr << "Warning: stock '" << cfg.simulate.stock_id
                          << "' has no distinct development condition for --push "
                          << cfg.simulate.push_pull_stops << " (using nearest nominal curve)\n";
            }
        }
    }

    std::unique_ptr<IGpuDevice> dev;
    if (backend == "vulkan") {
#if defined(FILM_ENABLE_VULKAN)
        dev = createVulkanDevice(shaderDir);
#endif
    } else {
#if defined(__APPLE__)
        dev = createMetalDevice(shaderDir);
#endif
    }
    if (!dev) {
        std::cerr << "Error: No GPU device for the " << backend << " backend\n";
        return 2;
    }
    RenderContext ctx(std::move(dev), std::move(*pack));
    if (!priorPath.empty()) {
        auto prior = ReflectancePriorRPR1::loadFile(priorPath.c_str());
        if (!prior) {
            std::cerr << "Error: Failed to load reflectance prior: " << priorPath << "\n";
            return 2;
        }
        ctx.setReflectancePrior(std::move(prior));
    }
    if (!cameraSsfPath.empty()) {
        CameraSensorObservation obs{};
        if (!loadCameraSsfJson(cameraSsfPath, obs.camera_ssf)) {
            std::cerr << "Error: Failed to load camera SSF JSON: " << cameraSsfPath << "\n";
            return 2;
        }
        obs.active = true;
        obs.input_is_camera_linear = cameraLinear;
        if (captureKelvin > 0.0f) {
            obs.capture_illum = illuminantAtLocusNorm(captureKelvin);
        } else {
            auto st = ctx.pack().resolveFilmStock(cfg.simulate.stock_id, cfg.simulate.push_pull_stops);
            obs.capture_illum = (cfg.simulate.match_working_white_balance && st)
                ? illuminantAtLocusNorm(st->reference_illuminant_kelvin)
                : illuminantD65Norm();
        }
        obs.luma_weights = fitCameraLumaWeights(obs.camera_ssf, obs.capture_illum);
        if (!cameraLinear && !cameraMatrixStr.empty()) {
            float m[9]{};
            std::istringstream ms(cameraMatrixStr);
            std::string tok;
            int idx = 0;
            while (std::getline(ms, tok, ',') && idx < 9) {
                if (!parseF32("--camera-matrix", tok, m[idx])) return 2;
                ++idx;
            }
            if (idx != 9 || ms.good()) {
                std::cerr << "Error: --camera-matrix expects exactly 9 comma-separated floats\n";
                return 2;
            }
            if (!invertWhitePreserving3x3(m, obs.rec2020_to_cam)) {
                std::cerr << "Error: --camera-matrix is singular\n";
                return 2;
            }
            obs.has_rec2020_to_cam = true;
        }
        cfg.simulate.camera_sensor = obs;
    }
    if (!ctx.prewarmAllPipelines(false)) {
        std::cerr << "Error: Failed to prewarm GPU pipelines\n";
        return 2;
    }

    std::vector<float> scenePixels;
    if (!inputPath.empty()) {
        if (!loadPPMorPFM(inputPath, linearInput, width, height, scenePixels)) {
            std::cerr << "Error: Failed to read PPM/PFM input: " << inputPath << "\n";
            return 2;
        }
    } else {
        scenePixels = makeChartPixels(chartKind, width, height);
    }

    auto inTex = ctx.device().createTexture({
        width, height, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
        TextureUsage::Sampled | TextureUsage::CopyDst, "CliInput"
    });
    if (!inTex.valid() || !ctx.device().uploadTexture2D(
            inTex,
            {reinterpret_cast<const uint8_t*>(scenePixels.data()), scenePixels.size() * sizeof(float)},
            width * 16)) {
        std::cerr << "Error: Failed to allocate or upload input GPU texture\n";
        if (inTex.valid()) ctx.device().destroyTexture(inTex);
        return 2;
    }

    auto outTex = ctx.device().createTexture({
        width, height, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
        TextureUsage::RenderTarget | TextureUsage::CopySrc, "CliOutput"
    });
    if (!outTex.valid()) {
        std::cerr << "Error: Failed to allocate output GPU texture\n";
        ctx.device().destroyTexture(inTex);
        return 2;
    }

    if (mode == "bench") {
        double coldWallMs = 0.0, coldGpuMs = 0.0, reprintWallMs = 0.0, reprintGpuSum = 0.0;
        constexpr int kReprints = 10;
        {
            StillSession still(ctx, 1024);
            auto t0 = std::chrono::steady_clock::now();
            auto rCold = still.render(inTex, 0xBEEF0001ull, cfg, outTex);
            auto t1 = std::chrono::steady_clock::now();
            if (!rCold.ok) {
                std::cerr << "Error: StillSession cold render failed\n";
                ctx.device().destroyTexture(outTex);
                ctx.device().destroyTexture(inTex);
                return 1;
            }
            coldWallMs = std::chrono::duration<double, std::milli>(t1 - t0).count();
            coldGpuMs  = rCold.total_gpu_ms;

            UnifiedGraphConfig reprintCfg = cfg; // Local copy so tweaks never leak to stream bench or saved output!
            auto t2 = std::chrono::steady_clock::now();
            for (int i = 0; i < kReprints; ++i) {
                reprintCfg.transmission_print.printer_lights_rgb[0] = 25.0f + 0.5f * static_cast<float>(i);
                auto rHit = still.render(inTex, 0xBEEF0001ull, reprintCfg, outTex);
                if (!rHit.ok) {
                    std::cerr << "Error: StillSession cached reprint failed\n";
                    ctx.device().destroyTexture(outTex);
                    ctx.device().destroyTexture(inTex);
                    return 1;
                }
                reprintGpuSum += rHit.total_gpu_ms;
            }
            auto t3 = std::chrono::steady_clock::now();
            reprintWallMs = std::chrono::duration<double, std::milli>(t3 - t2).count() / kReprints;
        }
        ctx.runtime().clearDevelopedCache();
        ctx.runtime().transientPool().purge();

        StreamConfig sc{};
        sc.simulate              = cfg.simulate;
        sc.medium                = cfg.medium;
        sc.transmission_print    = cfg.transmission_print;
        sc.paper_color           = cfg.paper_color;
        sc.direct_view           = cfg.direct_view;
        sc.digital_output        = cfg.digital_output;
        sc.display               = cfg.display;
        sc.ring_depth            = 2u;
        sc.enable_temporal_stats = true;

        StreamSession stream(ctx);
        if (!stream.prepare(width, height, PixelFormat::RGBA8Unorm, sc)) {
            std::cerr << "Error: StreamSession::prepare failed for requested stock/medium\n";
            ctx.device().destroyTexture(outTex);
            ctx.device().destroyTexture(inTex);
            return 2;
        }
        auto warmRes = stream.renderFrame(inTex, sc, outTex);
        if (!warmRes.ok) {
            std::cerr << "Error: StreamSession warm frame failed\n";
            ctx.device().destroyTexture(outTex);
            ctx.device().destroyTexture(inTex);
            return 1;
        }
        ctx.device().resetPeakTextureBytes();
        uint64_t steadyTexBytes = ctx.device().allocatedTextureBytes();
        uint64_t steadyBufBytes = ctx.device().allocatedBufferBytes();
        uint64_t steadyPool     = ctx.runtime().transientPoolAllocations();

        double gpuSum = 0.0;
        auto ts0 = std::chrono::steady_clock::now();
        for (uint32_t f = 0; f < benchFrames; ++f) {
            auto fr = stream.renderFrame(inTex, sc, outTex);
            if (!fr.ok) {
                std::cerr << "Error: StreamSession frame " << f << " failed\n";
                ctx.device().destroyTexture(outTex);
                ctx.device().destroyTexture(inTex);
                return 1;
            }
            gpuSum += fr.gpu_ms;
        }
        auto ts1 = std::chrono::steady_clock::now();

        double streamWallMs   = std::chrono::duration<double, std::milli>(ts1 - ts0).count() / benchFrames;
        double streamGpuMs    = gpuSum / benchFrames;
        uint64_t texDelta     = ctx.device().allocatedTextureBytes() - steadyTexBytes;
        uint64_t bufDelta     = ctx.device().allocatedBufferBytes()  - steadyBufBytes;
        uint64_t poolDelta    = ctx.runtime().transientPoolAllocations() - steadyPool;

        std::printf("[film-cli bench] %ux%u | GPU: %s | stock=%s | MTF=%d Halo=%d DIR=%d Grain=%d\n",
                    width, height, ctx.device().deviceName().c_str(), cfg.simulate.stock_id.c_str(),
                    cfg.simulate.enable_mtf, cfg.simulate.enable_halation, cfg.simulate.enable_dir, cfg.simulate.enable_grain);
        std::printf("  StillSession cold (proxy+full+print): wall=%.2f ms, gpu=%.2f ms\n", coldWallMs, coldGpuMs);
        std::printf("  StillSession cached re-print (avg 10): wall=%.2f ms (%.1f fps), gpu=%.2f ms (%.1f fps)\n",
                    reprintWallMs, 1000.0 / std::max(reprintWallMs, 1e-6),
                    reprintGpuSum / kReprints, 1000.0 / std::max(reprintGpuSum / kReprints, 1e-6));
        std::printf("  StreamSession steady (%u frames):     wall=%.2f ms (%.1f fps), gpu=%.2f ms (%.1f fps) | texDelta=%llu B, bufDelta=%llu B, poolDelta=%llu, peakVRAM=%.1f MB\n",
                    benchFrames, streamWallMs, 1000.0 / std::max(streamWallMs, 1e-6),
                    streamGpuMs, 1000.0 / std::max(streamGpuMs, 1e-6),
                    static_cast<unsigned long long>(texDelta), static_cast<unsigned long long>(bufDelta),
                    static_cast<unsigned long long>(poolDelta),
                    ctx.device().peakTextureBytes() / (1024.0 * 1024.0));
    } else {
        cfg.producer = (mode == "scan") ? ProducerKind::Scan : ProducerKind::Simulate;
        StillSession still(ctx, 1024);
        auto rr = still.render(inTex, 0x12345678ull, cfg, outTex);
        if (!rr.ok) {
            std::cerr << "Error: Render failed\n";
            ctx.device().destroyTexture(outTex);
            ctx.device().destroyTexture(inTex);
            return 1;
        }
        std::printf("[film-cli] Rendered %ux%u in %.2f ms GPU (solved_ev=%.3f EV, p50G=%.3f D)\n",
                    width, height, rr.total_gpu_ms, rr.solved_exposure_ev, rr.canonical_proxy_stats.p50_d[1]);
    }

    if (!outputPath.empty()) {
        std::vector<uint8_t> rgba(static_cast<size_t>(width) * height * 4);
        if (!ctx.device().readbackTexture2D(outTex, rgba, width * 4)) {
            std::cerr << "Error: GPU readback failed\n";
            ctx.device().destroyTexture(outTex);
            ctx.device().destroyTexture(inTex);
            return 1;
        }
        if (!writePPM8(outputPath, width, height, rgba)) {
            std::cerr << "Error: Failed to write output PPM: " << outputPath << "\n";
            ctx.device().destroyTexture(outTex);
            ctx.device().destroyTexture(inTex);
            return 2;
        }
        std::cout << "[film-cli] Wrote " << outputPath << "\n";
    }

    ctx.device().destroyTexture(outTex);
    ctx.device().destroyTexture(inTex);
    return 0;
}
