#include "VogelOfxRenderer.hpp"
#include "FotufilmBridge.h"

#include <algorithm>
#include <cmath>
#include <cstdlib>
#include <cstring>
#include <dlfcn.h>
#include <mutex>
#include <sys/stat.h>
#include <unistd.h>
#include <vector>

#ifdef FOTUFILM_VOGEL_ENABLED
#include "film/capi/film_capi.h"
#endif

namespace fotufilm {

#ifdef FOTUFILM_VOGEL_ENABLED

namespace {

bool fileExists(const std::string &path) {
    struct stat st{};
    return !path.empty() && ::stat(path.c_str(), &st) == 0;
}

std::string dirnameOf(const std::string &path) {
    auto pos = path.find_last_of('/');
    if (pos == std::string::npos) return "";
    if (pos == 0) return "/";
    return path.substr(0, pos);
}

std::vector<std::string> searchRoots(const std::string &resourcesPath) {
    std::vector<std::string> roots;
    if (!resourcesPath.empty()) roots.push_back(resourcesPath);

    Dl_info info{};
    if (dladdr(reinterpret_cast<const void *>(&fileExists), &info) != 0 && info.dli_fname) {
        std::string dir = dirnameOf(info.dli_fname);
        for (int i = 0; i < 8 && !dir.empty(); ++i) {
            roots.push_back(dir);
            roots.push_back(dir + "/Resources");
            std::string parent = dirnameOf(dir);
            if (parent == dir) break;
            dir = parent;
        }
    }

    char cwdBuf[4096] = {};
    if (::getcwd(cwdBuf, sizeof(cwdBuf))) {
        std::string dir(cwdBuf);
        for (int i = 0; i < 5 && !dir.empty(); ++i) {
            roots.push_back(dir);
            std::string parent = dirnameOf(dir);
            if (parent == dir) break;
            dir = parent;
        }
    }
    return roots;
}

bool hasAllRequiredShaderProbes(const std::string &dir) {
    static const char *kProbes[] = {
        "upstream_expose.metallib",
        "separable_blur_v16_mix.metallib",
        "hdr_histogram_reduce.metallib",
        "hdr_preview_composite.metallib",
        "fused_direct_view_frag.metallib",
        "display_pack_frag.metallib",
        "emulsion_deposit_dye.metallib",
        "print_expose_color.metallib",
        "scan_unmix_color_u16.metallib",
        "lens_pre_gate.metallib",
        "print_finishing_frag.metallib",
    };
    for (const char *name : kProbes) {
        if (!fileExists(dir + "/" + name)) return false;
    }
    return true;
}

std::string locateShaderDir(const std::string &resourcesPath) {
    if (const char *env = std::getenv("FOTUFILM_VOGEL_SHADERS"); env && env[0]) {
        std::string p(env);
        return fileExists(p + "/upstream_expose.metallib") ? p : "";
    }
    static const char *kRels[] = {
        "vogel/shaders/metal",
        "Resources/vogel/shaders/metal",
        "film-engine/build/shaders/metal",
        "build/engine/Resources/vogel/shaders/metal",
    };
    std::string partialFallback;
    for (const auto &root : searchRoots(resourcesPath)) {
        for (const char *rel : kRels) {
            std::string cand = root + "/" + rel;
            if (hasAllRequiredShaderProbes(cand)) return cand;
            if (partialFallback.empty() && fileExists(cand + "/upstream_expose.metallib")) {
                partialFallback = cand;
            }
        }
    }
    return partialFallback;
}

std::string locatePackPath(const std::string &resourcesPath) {
    if (const char *env = std::getenv("FOTUFILM_VOGEL_PACK"); env && env[0]) {
        std::string p(env);
        return fileExists(p) ? p : "";
    }
    static const char *kRels[] = {
        "vogel/full_catalog.ffpack",
        "Resources/vogel/full_catalog.ffpack",
        "film-engine/build/assets/full_catalog.ffpack",
        "build/engine/Resources/vogel/full_catalog.ffpack",
    };
    for (const auto &root : searchRoots(resourcesPath)) {
        for (const char *rel : kRels) {
            std::string cand = root + "/" + rel;
            if (fileExists(cand)) return cand;
        }
    }
    return "";
}

std::string locateReflectancePriorPath(const std::string &resourcesPath) {
    if (const char *env = std::getenv("FOTUFILM_VOGEL_RPR1"); env && env[0]) {
        std::string p(env);
        return fileExists(p) ? p : "";
    }
    static const char *kRels[] = {
        "rec2020-reflectance-prior.coeff",
        "vogel/rec2020-reflectance-prior.coeff",
        "Resources/rec2020-reflectance-prior.coeff",
        "Sources/FotufilmCore/Resources/rec2020-reflectance-prior.coeff",
        "build/engine/Resources/rec2020-reflectance-prior.coeff",
    };
    for (const auto &root : searchRoots(resourcesPath)) {
        for (const char *rel : kRels) {
            std::string cand = root + "/" + rel;
            if (fileExists(cand)) return cand;
        }
    }
    return "";
}

std::string lastCapiError(const char *fallback) {
    const char *msg = ff_last_error_message();
    return (msg && msg[0]) ? std::string(msg) : std::string(fallback);
}

// Process-wide shared Vogel Metal context (prewarmed once across all OFX nodes in Resolve).
// `renderMu` serializes all C API calls sharing `ctx` so Resolve's kOfxImageEffectRenderInstanceSafe
// concurrent renders never race on RenderContext / SpectralLUTCache / TransientTexturePool (W1).
struct SharedVogelContext {
    std::mutex mu;
    std::mutex renderMu;
    ff_context_t ctx = nullptr;

    ff_context_t acquire(const std::string &resourcesPath, std::string &errorOut) {
        std::lock_guard<std::mutex> lock(mu);
        if (ctx) return ctx;

        std::string shaderDir = locateShaderDir(resourcesPath);
        if (shaderDir.empty()) {
            errorOut = "Vogel Metal shaders not found (expected Contents/Resources/vogel/shaders/metal or FOTUFILM_VOGEL_SHADERS)";
            return nullptr;
        }
        std::string packPath = locatePackPath(resourcesPath);
        if (packPath.empty()) {
            errorOut = "Vogel film catalog pack not found (expected Contents/Resources/vogel/full_catalog.ffpack or FOTUFILM_VOGEL_PACK)";
            return nullptr;
        }

        ff_context_desc_t desc{};
        desc.backend = FF_GPU_METAL;
        desc.compiled_shader_dir = shaderDir.c_str();
        desc.initial_pack_path = packPath.c_str();
        desc.lut_cache_entries = 64;
        desc.transient_pool_bytes = 256ull * 1024ull * 1024ull;

        ff_context_t created = nullptr;
        ff_status_t st = ff_context_create(&desc, &created);
        if (st != FF_OK || !created) {
            errorOut = "Vogel context create failed: " + lastCapiError("unknown");
            return nullptr;
        }
        std::string rprPath = locateReflectancePriorPath(resourcesPath);
        if (!rprPath.empty()) {
            (void)ff_context_load_reflectance_prior(created, rprPath.c_str());
        }
        st = ff_context_prewarm_pipelines(created, nullptr, 0);
        if (st != FF_OK) {
            ff_context_destroy(created);
            errorOut = "Vogel Metal pipeline prewarm failed: " + lastCapiError("unknown");
            return nullptr;
        }
        ctx = created;
        return ctx;
    }

    ~SharedVogelContext() {
        if (ctx) {
            ff_context_destroy(ctx);
            ctx = nullptr;
        }
    }
};

SharedVogelContext &sharedContext() {
    static SharedVogelContext instance;
    return instance;
}

uint32_t transferModeFor(Encoding enc) noexcept {
    switch (enc) {
    case Encoding::Rec709Gamma24:       return 1u;
    case Encoding::SRGB:                return 2u;
    case Encoding::DaVinciIntermediate: return 3u;
    case Encoding::ACEScct:             return 4u;
    case Encoding::ACEScg:
    case Encoding::LinearRec709:
    case Encoding::LinearDisplayP3:
    case Encoding::LinearRec2020:
    default:                            return 0u;
    }
}

bool isReversalStockID(const std::string &id) {
    static const char *kReversals[] = {
        "astia100f", "provia100f", "velvia50", "ektachromee100",
        "kodachrome25", "kodachrome64", "kodachrome200",
        "agfachrome50", "agfachrome100", "agfachrome200",
        "aerochrome1443", "infraredcolor", "example-reversal-64", "instaxmini", "instaxwide",
    };
    for (const char *s : kReversals) {
        if (id == s) return true;
    }
    return false;
}

bool isMonochromeStockID(const std::string &id) {
    static const char *kMonos[] = {
        "acros100", "delta400", "delta3200", "doublex5222", "example-monochrome-100",
        "fp4plus125", "hp5plus400", "panfplus50", "sfx200", "tmax100", "trix400",
    };
    for (const char *s : kMonos) {
        if (id == s) return true;
    }
    return false;
}

const char *nativePrintMediumForStock(const std::string &id) {
    if (id == "vision500t" || id == "vision250d" || id == "vision200t" || id == "vision50d"
        || id == "vision500t5279" || id == "vision2500t5218" || id == "vision2expression500t"
        || id == "verita200d") return "vision2383";
    if (id == "exr100t") return "exr-5386";
    if (id == "doublex5222") return "kodak-2302";
    if (id == "eterna500" || id == "eternavivid500" || id == "eternavivid160" || id == "reala500d"
        || id == "f64d" || id == "f250") return "eterna-cp";
    if (id == "phoenix200") return "screen";
    return nullptr;
}

void resolveGateMM(const std::string &formatID, float coverage, int width, int height,
                   float &outW, float &outH) {
    float h = 0.0f;
    if (formatID == "8mm")               h = 3.68f;
    else if (formatID == "super8")       h = 4.0f;
    else if (formatID == "16mm")         h = 7.4f;
    else if (formatID == "standard16")   h = 7.49f;
    else if (formatID == "academy35")    h = 16.0f;
    else if (formatID == "super35")      h = 18.7f;
    else if (formatID == "65mm")         h = 23.01f;
    else if (formatID == "35mm")         h = 24.0f;
    else if (formatID == "120")          h = 56.0f;
    else if (formatID == "4x5")          h = 95.0f;
    else if (formatID == "instaxmini")   h = 46.0f;
    else if (formatID == "instaxsquare") h = 62.0f;
    else if (formatID == "instaxwide")   h = 62.0f;
    else {
        outW = 0.0f;
        outH = 0.0f;
        return;
    }
    // Derive gate mm from picture aspect matching FotufilmCore's Options.pixelsPerMM(width:height:)
    // (short edge spans format.frameHeightMM * frameCoverage; both axes share identical pxPerMM).
    const float cov = std::clamp(coverage, 0.05f, 1.0f);
    const float shortPx = static_cast<float>(std::max(1, std::min(width, height)));
    const float pxPerMM = shortPx / (h * cov);
    outW = static_cast<float>(std::max(1, width)) / pxPerMM;
    outH = static_cast<float>(std::max(1, height)) / pxPerMM;
}

bool isTungstenStockID(const std::string &id) {
    static const char *kTung[] = {
        "vision500t", "vision200t", "vision500t5279", "vision2500t5218", "vision2expression500t",
        "exr100t", "cinestill800t", "eterna500", "eternavivid500", "eternavivid160", "f250",
    };
    for (const char *s : kTung) {
        if (id == s) return true;
    }
    return false;
}

// Scene illuminant + Temperature/Tint relative to the stock's calibrated reference illuminant.
// Lower Kelvin adds warm scene light (matching EditorControlCatalogue & WhiteBalance.swift).
void computeSceneLightGains(const std::string &stockID,
                            float sceneIlluminantKelvin,
                            float temperatureKelvin,
                            float tint,
                            float outGains[3]) {
    const bool hasExplicitLight = (sceneIlluminantKelvin > 100.0f);
    if (!hasExplicitLight && std::fabs(temperatureKelvin - 6504.0f) < 0.5f && std::fabs(tint) < 1e-3f) {
        outGains[0] = 1.0f;
        outGains[1] = 1.0f;
        outGains[2] = 1.0f;
        return;
    }
    const double refK = isTungstenStockID(stockID) ? 3200.0 : 5500.0;
    const double baseK = hasExplicitLight ? std::clamp<double>(sceneIlluminantKelvin, 1000.0, 25000.0) : refK;
    const double miredDisp = (1e6 / std::clamp<double>(temperatureKelvin, 1000.0, 25000.0)) - (1e6 / 6504.0);
    const double effMired = std::max(1e6 / 25000.0, (1e6 / baseK) + miredDisp);
    const double effK = std::clamp(1e6 / effMired, 1000.0, 25000.0);

    auto locusXY = [](double t, double &x, double &y) {
        t = std::clamp(t, 1667.0, 25000.0);
        if (t >= 4000.0) {
            if (t <= 7000.0) {
                x = 0.244063 + 0.09911e3 / t + 2.9678e6 / (t * t) - 4.6070e9 / (t * t * t);
            } else {
                x = 0.237040 + 0.24748e3 / t + 1.9018e6 / (t * t) - 2.0064e9 / (t * t * t);
            }
            y = -3.000 * x * x + 2.870 * x - 0.275;
        } else {
            x = -0.2661239e9 / (t * t * t) - 0.2343589e6 / (t * t) + 0.8776956e3 / t + 0.179910;
            y = -1.1063814 * x * x * x - 1.34811020 * x * x + 2.18555832 * x - 0.20219683;
        }
    };
    auto xyToRec2020 = [](double x, double y, double rgb[3]) {
        double Y = 1.0;
        double X = (y > 1e-6) ? (x / y) : 0.0;
        double Z = (y > 1e-6) ? ((1.0 - x - y) / y) : 0.0;
        rgb[0] =  1.7166511880 * X - 0.3556707838 * Y - 0.2533662814 * Z;
        rgb[1] = -0.6666843518 * X + 1.6164812366 * Y + 0.0157685458 * Z;
        rgb[2] =  0.0176398574 * X - 0.0427706133 * Y + 0.9421031212 * Z;
    };

    double sx = 0.3127, sy = 0.3290;
    locusXY(effK, sx, sy);
    if (std::fabs(tint) > 1e-4f) {
        double d = -2.0 * sx + 12.0 * sy + 3.0;
        double u = (4.0 * sx) / d;
        double v = (6.0 * sy) / d;
        double x1 = 0, y1 = 0, x2 = 0, y2 = 0;
        locusXY(effK + 10.0, x1, y1);
        locusXY(effK - 10.0, x2, y2);
        double d1 = -2.0 * x1 + 12.0 * y1 + 3.0;
        double d2 = -2.0 * x2 + 12.0 * y2 + 3.0;
        double tu = (4.0 * x1) / d1 - (4.0 * x2) / d2;
        double tv = (6.0 * y1) / d1 - (6.0 * y2) / d2;
        double len = std::hypot(tu, tv);
        if (len > 1e-9) {
            double nu = -tv / len, nv = tu / len;
            if (nv < 0.0) { nu = -nu; nv = -nv; }
            double shift = static_cast<double>(tint) / 10000.0;
            u += nu * shift;
            v += nv * shift;
            double denom = 2.0 * u - 8.0 * v + 4.0;
            if (std::fabs(denom) > 1e-6) {
                sx = (3.0 * u) / denom;
                sy = (2.0 * v) / denom;
            }
        }
    }
    double rx = 0.3127, ry = 0.3290;
    locusXY(refK, rx, ry);

    double srcRGB[3], refRGB[3];
    xyToRec2020(sx, sy, srcRGB);
    xyToRec2020(rx, ry, refRGB);
    outGains[0] = static_cast<float>(std::max(srcRGB[0], 1e-6) / std::max(refRGB[0], 1e-6));
    outGains[1] = static_cast<float>(std::max(srcRGB[1], 1e-6) / std::max(refRGB[1], 1e-6));
    outGains[2] = static_cast<float>(std::max(srcRGB[2], 1e-6) / std::max(refRGB[2], 1e-6));
}

// Applies approximate Rec.2020 spectral transmittance for standard Wratten / ND / CC filter IDs.
void applyLensFilterIDGains(const std::string &id, float gains[3]) {
    if (id.empty() || id == "none") return;
    float f[3] = {1.0f, 1.0f, 1.0f};
    if (id == "w85b" || id == "85b")       { f[0] = 0.88f; f[1] = 0.56f; f[2] = 0.28f; }
    else if (id == "w85" || id == "85")    { f[0] = 0.89f; f[1] = 0.60f; f[2] = 0.33f; }
    else if (id == "w81a" || id == "81a")  { f[0] = 0.90f; f[1] = 0.80f; f[2] = 0.67f; }
    else if (id == "w81b" || id == "81b")  { f[0] = 0.90f; f[1] = 0.76f; f[2] = 0.60f; }
    else if (id == "w80a" || id == "80a")  { f[0] = 0.17f; f[1] = 0.32f; f[2] = 0.56f; }
    else if (id == "w80b" || id == "80b")  { f[0] = 0.24f; f[1] = 0.40f; f[2] = 0.62f; }
    else if (id == "w82a" || id == "82a")  { f[0] = 0.72f; f[1] = 0.82f; f[2] = 0.90f; }
    else if (id == "w25" || id == "25")    { f[0] = 0.86f; f[1] = 0.03f; f[2] = 0.005f; }
    else if (id == "w21" || id == "21")    { f[0] = 0.88f; f[1] = 0.25f; f[2] = 0.01f; }
    else if (id == "w15" || id == "15")    { f[0] = 0.90f; f[1] = 0.68f; f[2] = 0.03f; }
    else if (id == "w8" || id == "8")      { f[0] = 0.90f; f[1] = 0.84f; f[2] = 0.12f; }
    else if (id == "w11" || id == "11")    { f[0] = 0.35f; f[1] = 0.68f; f[2] = 0.22f; }
    else if (id == "fld" || id == "fl-d")  { f[0] = 0.78f; f[1] = 0.48f; f[2] = 0.82f; }
    else if (id == "nd03")                 { f[0] = f[1] = f[2] = 0.50f; }
    else if (id == "nd06")                 { f[0] = f[1] = f[2] = 0.25f; }
    else if (id == "nd09")                 { f[0] = f[1] = f[2] = 0.125f; }
    else if (id == "cc20m")                { f[0] = 0.88f; f[1] = 0.63f; f[2] = 0.88f; }
    else if (id == "cc20g")                { f[0] = 0.63f; f[1] = 0.88f; f[2] = 0.63f; }
    else return;
    gains[0] *= f[0];
    gains[1] *= f[1];
    gains[2] *= f[2];
}

bool resolveMedium(ff_context_t ctx,
                   const std::string &stockID,
                   const std::string &paperID,
                   ff_medium_kind_t &outMedium,
                   std::string &outPrintOrPaper,
                   std::string &errorOut) {
    outPrintOrPaper.clear();
    const bool isReversal = isReversalStockID(stockID);
    const bool isMono = isMonochromeStockID(stockID);

    if (paperID == "negative") {
        outMedium = FF_MEDIUM_DIRECT_VIEW;
        return true;
    }
    if (paperID == "cineon-log") {
        outMedium = isReversal ? FF_MEDIUM_DIRECT_VIEW : FF_MEDIUM_DIGITAL_OUTPUT;
        return true;
    }

    auto pickPrint = [&](const char *pid) -> bool {
        if (!ff_pack_has_print(ctx, pid)) {
            errorOut = std::string("Print stock '") + pid + "' missing from Vogel pack (no fallback to Halide).";
            return false;
        }
        outMedium = FF_MEDIUM_TRANSMISSION_PRINT;
        outPrintOrPaper = pid;
        return true;
    };
    auto pickPaper = [&](const char *pid) -> bool {
        if (isMono) {
            outMedium = FF_MEDIUM_DIGITAL_OUTPUT;
            return true;
        }
        if (!ff_pack_has_paper(ctx, pid)) {
            errorOut = std::string("Paper '") + pid + "' missing from Vogel pack (no fallback to Halide).";
            return false;
        }
        outMedium = FF_MEDIUM_REFLECTION_PAPER_COLOR;
        outPrintOrPaper = pid;
        return true;
    };

    if (paperID.empty() || paperID == "match-film-output") {
        if (isReversal) {
            outMedium = FF_MEDIUM_DIRECT_VIEW;
            return true;
        }
        if (const char *nativeMedium = nativePrintMediumForStock(stockID)) {
            if (std::strcmp(nativeMedium, "screen") == 0) {
                outMedium = FF_MEDIUM_DIGITAL_OUTPUT;
                return true;
            }
            return pickPrint(nativeMedium);
        }
        if (isMono) {
            outMedium = FF_MEDIUM_DIGITAL_OUTPUT;
            return true;
        }
        return pickPaper("ektacolor-edge");
    }

    if (paperID == "vision-2383" || paperID == "vision2383") return pickPrint("vision2383");
    if (paperID == "vision-2393" || paperID == "vision2393") return pickPrint("vision2393");
    if (paperID == "eterna-cp")                              return pickPrint("eterna-cp");
    if (paperID == "eterna-cp-3521xd")                       return pickPrint("eterna-cp-3521xd");
    if (paperID == "exr-5386")                               return pickPrint("exr-5386");
    if (paperID == "agfa-cp30")                              return pickPrint("agfa-cp30");
    if (paperID == "kodak-2302")                             return isMono ? pickPrint("kodak-2302") : pickPaper("ektacolor-edge");
    if (paperID == "ektacolor-edge")                         return pickPaper("ektacolor-edge");
    if (paperID == "endura-premier")                         return pickPaper("endura-premier");
    if (paperID == "crystal-archive")                        return pickPaper("crystal-archive");
    if (paperID == "ilfochrome-cps-1k")                      return pickPaper("ilfochrome-cps-1k");
    if (paperID == "ilfochrome-clm-1k")                      return pickPaper("ilfochrome-clm-1k");
    if (paperID == "screen" || paperID == "lab-scan" || paperID == "telecine") {
        outMedium = isReversal ? FF_MEDIUM_DIRECT_VIEW : FF_MEDIUM_DIGITAL_OUTPUT;
        return true;
    }

    errorOut = "Unsupported output medium '" + paperID + "' on Vogel (no fallback to Halide).";
    return false;
}

}  // namespace

struct VogelOfxSession::Impl {
    ff_context_t ctx = nullptr;
    ff_session_stream_t stream = nullptr;
    ff_surface_t cpuOutSurface = nullptr;
    int cpuOutW = 0;
    int cpuOutH = 0;
    int preparedW = 0;
    int preparedH = 0;
    ff_pixel_format_t preparedFmt = FF_FMT_RGBA16_FLOAT;
    std::string preparedKey;
    std::vector<float> cpuWork;

    ~Impl() { purge(); }

    void purge() {
        std::lock_guard<std::mutex> renderLock(sharedContext().renderMu);
        if (cpuOutSurface && ctx) {
            ff_surface_destroy(ctx, cpuOutSurface);
            cpuOutSurface = nullptr;
        }
        if (stream) {
            ff_session_stream_destroy(stream);
            stream = nullptr;
        }
        cpuOutW = cpuOutH = 0;
        preparedW = preparedH = 0;
        preparedKey.clear();
        cpuWork.clear();
        cpuWork.shrink_to_fit();
    }

    bool ensurePrepared(const std::string &resourcesPath,
                        ff_pixel_format_t targetFormat,
                        const VogelOfxRequest &req,
                        ff_stream_desc_t &desc,
                        std::string &stockIDHold,
                        std::string &printIDHold,
                        std::string &errorOut) {
        ctx = sharedContext().acquire(resourcesPath, errorOut);
        if (!ctx) return false;

        if (!stream) {
            ff_status_t st = ff_session_stream_create(ctx, &stream);
            if (st != FF_OK || !stream) {
                errorOut = "Vogel StreamSession creation failed: " + lastCapiError("unknown");
                return false;
            }
        }

        stockIDHold = req.stockID;
        if (stockIDHold.empty() || !ff_pack_has_stock(ctx, stockIDHold.c_str())) {
            errorOut = "Film stock '" + stockIDHold + "' is not in the Vogel pack (no fallback to Halide).";
            return false;
        }

        ff_medium_kind_t medium = FF_MEDIUM_DIGITAL_OUTPUT;
        if (!resolveMedium(ctx, stockIDHold, req.paperID, medium, printIDHold, errorOut)) {
            return false;
        }

        ff_stream_desc_init_default(&desc);
        desc.stock_id = stockIDHold.c_str();
        desc.print_id = printIDHold.empty() ? nullptr : printIDHold.c_str();
        desc.medium = medium;
        desc.exposure_ev = req.exposureEV;
        desc.push_pull_stops = req.pushPullStops;
        desc.print_exposure_ev = req.screenExposureEV;
        for (int c = 0; c < 3; ++c) {
            desc.printer_lights_rgb[c] = req.printerLights[c];
            // W18: screenCMY belongs only to Digital Reference / Lab Scan, never reflection color paper.
            desc.dichroic_cmy[c] = (medium == FF_MEDIUM_REFLECTION_PAPER_COLOR) ? 0.0f : req.screenCMY[c];
        }
        if (req.printerProfileEnabled && medium == FF_MEDIUM_REFLECTION_PAPER_COLOR) {
            desc.printer_profile_enabled = 1;
            desc.printer_magenta = std::clamp(req.printerMagenta, 0.0f, 1.2f);
            desc.printer_yellow = std::clamp(req.printerYellow, 0.0f, 1.2f);
            if (req.printerLampKelvin > 0.0f) desc.enlarger_kelvin = req.printerLampKelvin;
        }
        const bool isCineonLog = (req.paperID == "cineon-log" && !isReversalStockID(stockIDHold));
        uint32_t digitalStyle = static_cast<uint32_t>(FF_DIGITAL_STYLE_LEGACY);
        if (isCineonLog) {
            digitalStyle = static_cast<uint32_t>(FF_DIGITAL_STYLE_CINEON_LOG);
        } else if (req.paperID == "screen") {
            if (req.digitalReference == 0) digitalStyle = static_cast<uint32_t>(FF_DIGITAL_STYLE_REFERENCE_EXPOSURE);
            else if (req.digitalReference == 1) digitalStyle = static_cast<uint32_t>(FF_DIGITAL_STYLE_GRADED_PRINT);
            else digitalStyle = static_cast<uint32_t>(FF_DIGITAL_STYLE_AUTO_LEVELS);
        } else if (req.paperID == "lab-scan") {
            digitalStyle = static_cast<uint32_t>(FF_DIGITAL_STYLE_AUTO_LEVELS);
        } else if (req.paperID == "telecine") {
            digitalStyle = static_cast<uint32_t>(FF_DIGITAL_STYLE_GRADED_PRINT);
        } else if (medium == FF_MEDIUM_DIGITAL_OUTPUT) {
            if (req.digitalReference == 0) digitalStyle = static_cast<uint32_t>(FF_DIGITAL_STYLE_REFERENCE_EXPOSURE);
            else if (req.digitalReference == 1) digitalStyle = static_cast<uint32_t>(FF_DIGITAL_STYLE_GRADED_PRINT);
            else digitalStyle = static_cast<uint32_t>(FF_DIGITAL_STYLE_AUTO_LEVELS);
        }
        const bool isAutoLevels = (digitalStyle == static_cast<uint32_t>(FF_DIGITAL_STYLE_AUTO_LEVELS));

        desc.digital_reference_style = digitalStyle;
        desc.digital_paper_grade = (digitalStyle == static_cast<uint32_t>(FF_DIGITAL_STYLE_LEGACY))
            ? std::max(0.25f, req.screenGrade * 0.5f)
            : std::clamp(req.screenGrade, 0.0f, 5.0f);
        desc.enable_mtf = 1;
        desc.enable_halation = (req.halationScale > 0.0f) ? 1 : 0;
        desc.enable_dir = (req.couplerScale > 0.0f) ? 1 : 0;
        desc.bleach_bypass = req.bleachBypass;
        desc.ring_depth = 2;
        uint32_t frameOffset = req.grainFrozen ? 0u : static_cast<uint32_t>(req.frameIndex * 2654435761ull);
        desc.base_frame_seed = req.seed + frameOffset;
        desc.freeze_grain = 1; // Resolve supplies the exact deterministic per-frame seed (or frozen seed)
        desc.ofx_premultiplied = req.premultiplied ? 1 : 0;
        desc.ofx_fit_gamut = (req.fitGamut && !isCineonLog) ? 1 : 0;
        desc.enable_temporal_stats = (isAutoLevels && !isCineonLog) ? 1 : 0;
        desc.apply_ema_auto_exposure = (isAutoLevels && isReversalStockID(stockIDHold) && !isCineonLog) ? 1 : 0;
        desc.display_gamut = isCineonLog ? FF_GAMUT_REC2020 : FF_GAMUT_DISPLAY_P3;
        desc.display_transfer = FF_TRANSFER_LINEAR;

        resolveGateMM(req.formatID, req.frameCoverage, req.width, req.height, desc.gate_width_mm, desc.gate_height_mm);
        computeSceneLightGains(stockIDHold, req.sceneIlluminantKelvin, req.temperatureKelvin, req.tint, desc.wb_gains);

        // Apply lens filter stack spectral gains & metering compensation into linear scene WB.
        float filtGains[3] = {1.0f, 1.0f, 1.0f};
        bool anyFilter = false;
        for (int i = 0; i < 3; ++i) {
            if (!req.lensFilterIDs[i].empty() && req.lensFilterIDs[i] != "none") {
                applyLensFilterIDGains(req.lensFilterIDs[i], filtGains);
                anyFilter = true;
            }
        }
        if (anyFilter) {
            float comp = 1.0f;
            if (req.lensMetering == 2) {
                float y = 0.2627f * filtGains[0] + 0.6780f * filtGains[1] + 0.0593f * filtGains[2];
                comp = 1.0f / std::max(y, 1e-4f);
            } else if (req.lensMetering == 3) {
                comp = 1.0f / std::max(filtGains[1], 1e-4f);
            }
            for (int c = 0; c < 3; ++c) desc.wb_gains[c] *= filtGains[c] * comp;
        }

        // Expired film ageing + long-exposure reciprocity curve shifts & fog.
        constexpr float kLog10Of2 = 0.3010299956639812f;
        float expiredGrainMult = 1.0f;
        const float years = std::clamp(req.expiredYears, 0.0f, 100.0f);
        if (years > 0.0f) {
            const float decades = years / 10.0f;
            const float w[3] = {0.7f, 1.0f, 1.3f};
            float fogSum = 0.0f;
            for (int c = 0; c < 3; ++c) {
                float lostStops = decades * w[c];
                float fog = 0.08f * lostStops;
                desc.curve_logh_shift[c] += lostStops * kLog10Of2;
                desc.curve_fog_d[c] += fog;
                fogSum += fog;
            }
            expiredGrainMult = 1.0f + fogSum / 3.0f;
        }
        if (req.shutterSeconds > 1.0f) {
            const float decades = std::log10(std::min(req.shutterSeconds, 3600.0f));
            const bool mono = isMonochromeStockID(stockIDHold);
            const float rw[3] = {mono ? 1.0f : 1.2f, mono ? 1.0f : 0.8f, 1.0f};
            for (int c = 0; c < 3; ++c) {
                desc.curve_logh_shift[c] += 0.33f * decades * rw[c] * kLog10Of2;
            }
        }
        desc.print_correction = isCineonLog ? 0.0f : std::clamp(req.printCorrection, 0.0f, 1.0f);

        // Physical micro-emulsion grain controls (Vogel always runs the physical emulsion model).
        const float effGrain = std::max(req.grainScale, 0.0f) * expiredGrainMult;
        if (req.mottleOverride != 0) {
            desc.grain_mottle_share_override = std::clamp(req.mottleShare, 0.0f, 0.9f);
            desc.grain_mottle_ratio_override = 8.0f;
        }
        desc.grain_size_scale   = std::clamp(req.filmGrainSize, 0.25f, 4.0f);
        desc.grain_softness     = std::clamp(req.filmScanSoftness, 0.0f, 3.0f);
        desc.grain_colour_scale = std::clamp(req.filmColourGrain, 0.0f, 1.0f);
        for (int c = 0; c < 3; ++c) {
            desc.grain_layer_weights_scale[c] = std::clamp(req.filmLayerScale[c], 0.0f, 3.0f);
        }
        desc.enable_grain = (effGrain > 0.0f) ? 1 : 0;
        desc.grain_scale  = effGrain;

        // Extended halation controls.
        desc.halation_scale = std::max(req.halationScale, 0.0f);
        desc.halation_source_colour = std::clamp(req.halationColour, 0.0f, 1.0f);
        const float *hs = req.halationSpectrumStops;
        desc.halation_rgb_gain[0] = std::pow(2.0f, 0.25f * hs[4] + 0.50f * hs[5] + 0.25f * hs[6]);
        desc.halation_rgb_gain[1] = std::pow(2.0f, 0.25f * hs[2] + 0.50f * hs[3] + 0.25f * hs[4]);
        desc.halation_rgb_gain[2] = std::pow(2.0f, 0.25f * hs[0] + 0.50f * hs[1] + 0.25f * hs[2]);

        // Extended DIR couplers & chromatic fringe.
        desc.dir_scale = std::max(req.couplerScale, 0.0f);
        desc.coupler_reach_scale = std::clamp(req.couplerReach, 0.0f, 3.0f);
        desc.coupler_self_scale  = std::clamp(req.couplerSelf, 0.0f, 3.0f);
        desc.coupler_rg_scale    = std::clamp(req.couplerRedGreen, 0.0f, 3.0f);
        desc.coupler_gb_scale    = std::clamp(req.couplerGreenBlue, 0.0f, 3.0f);
        desc.chromatic_fringe_amount    = std::clamp(req.fringeAmount, 0.0f, 1.0f);
        desc.chromatic_fringe_radius_mm = (req.fringeRadiusUM > 0.0f) ? (req.fringeRadiusUM * 0.001f) : 0.0f;

        // Camera & printer preflash, flare, enlarger Callier, viewing light, negative viewing, print detail.
        desc.camera_preflash = std::clamp(req.cameraPreflash + std::max(req.flareScale, 0.0f) * 0.005f, 0.0f, 0.25f);
        desc.print_preflash  = isCineonLog ? 0.0f : std::clamp(req.printerPreflash, 0.0f, 0.10f);
        desc.viewing_flare   = isCineonLog ? 0.0f : std::clamp(std::max(req.flareScale, 0.0f) * 0.015f, 0.0f, 0.25f);
        desc.callier_blend   = (medium == FF_MEDIUM_REFLECTION_PAPER_COLOR && req.enlargerMode == 1) ? 1.0f : 0.0f;
        if (req.printLightValue >= 1000.0f) {
            desc.print_viewing_kelvin = std::clamp(req.printLightValue, 1000.0f, 25000.0f);
        } else {
            const int pli = static_cast<int>(std::lround(req.printLightValue));
            if (pli == 1) desc.print_viewing_kelvin = 5003.0f;
            else if (pli == 2) desc.print_viewing_kelvin = 2856.0f;
            else if (pli == 3) desc.print_viewing_kelvin = 6504.0f;
        }
        desc.negative_viewing_mode = (req.paperID == "negative")
            ? ((req.negativeViewingMode == 2) ? 2u : 1u)
            : 0u;

        float effShadowDetail = std::clamp(req.shadowDetail, 0.0f, 1.0f);
        float effHiDetail     = std::clamp(req.highlightDetail, 0.0f, 1.0f);
        float labContrastDelta = 0.0f;
        float labSatDelta      = 0.0f;
        if (req.paperID == "lab-scan") {
            const float dodging = std::clamp(req.labScanDodging, 0.0f, 2.0f);
            const float look    = std::clamp(req.labScanLook, 0.0f, 1.0f);
            effShadowDetail = std::clamp(effShadowDetail + (dodging - 1.0f) * 0.25f, 0.0f, 1.0f);
            effHiDetail     = std::clamp(effHiDetail + (dodging - 1.0f) * 0.15f, 0.0f, 1.0f);
            labContrastDelta = (look - 1.0f) * 0.14f;
            if (!isMonochromeStockID(stockIDHold)) labSatDelta = (look - 1.0f) * 0.12f;
        }
        desc.shadow_detail    = isCineonLog ? 0.0f : effShadowDetail;
        desc.highlight_detail = isCineonLog ? 0.0f : effHiDetail;

        // Pre-emulsion scene shaping matches FotufilmCore/Exposure.h creative_exposure (W14).
        desc.scene_highlights        = std::clamp(req.highlights, -1.0f, 1.0f);
        desc.scene_shadows           = std::clamp(req.shadows, -1.0f, 1.0f);
        desc.scene_saturation_offset = std::clamp(req.saturation - 1.0f, -1.0f, 1.0f);
        desc.scene_vibrance          = std::clamp(req.vibrance, -1.0f, 1.0f);

        // Post-print Lab Scan look adjustments stay on OutputGrade (disabled on Cineon Log).
        desc.grade_contrast   = isCineonLog ? 0.0f : labContrastDelta;
        desc.grade_saturation = isCineonLog ? 0.0f : labSatDelta;
        desc.enable_output_grade = (!isCineonLog && (std::fabs(desc.grade_contrast) > 1e-4f ||
                                    std::fabs(desc.grade_saturation) > 1e-4f)) ? 1 : 0;

        char keyBuf[640];
        std::snprintf(keyBuf, sizeof(keyBuf),
                      "%s|%u|%s|%.6f|%u|%.6f|%.6f|%u|%.6f,%.6f,%.6f|%.6f,%.6f,%.6f|%.6f",
                      stockIDHold.c_str(), static_cast<unsigned>(medium),
                      printIDHold.c_str(), req.pushPullStops, digitalStyle,
                      desc.callier_blend, desc.print_viewing_kelvin, desc.negative_viewing_mode,
                      desc.curve_logh_shift[0], desc.curve_logh_shift[1], desc.curve_logh_shift[2],
                      desc.curve_fog_d[0], desc.curve_fog_d[1], desc.curve_fog_d[2],
                      desc.print_correction);
        std::string key(keyBuf);

        if (preparedW != req.width || preparedH != req.height ||
            preparedFmt != targetFormat || preparedKey != key) {
            preparedW = 0;
            preparedH = 0;
            preparedKey.clear();
            ff_status_t st = ff_stream_prepare(stream,
                                               static_cast<uint32_t>(req.width),
                                               static_cast<uint32_t>(req.height),
                                               targetFormat,
                                               &desc);
            if (st != FF_OK) {
                errorOut = "Vogel StreamSession prepare failed: " + lastCapiError("unknown");
                return false;
            }
            preparedW = req.width;
            preparedH = req.height;
            preparedFmt = targetFormat;
            preparedKey = key;
        }
        return true;
    }
};

VogelOfxSession::VogelOfxSession() : impl_(std::make_unique<Impl>()) {}
VogelOfxSession::~VogelOfxSession() = default;

bool VogelOfxSession::isCompiledIn() noexcept { return true; }

void VogelOfxSession::purge() {
    if (impl_) impl_->purge();
}

bool VogelOfxSession::renderMetal(const std::string &resourcesPath,
                                  void *metalQueue,
                                  void *srcMtlBuffer,
                                  int srcRowBytes,
                                  void *dstMtlBuffer,
                                  int dstRowBytes,
                                  bool waitForCompletion,
                                  const VogelOfxRequest &req,
                                  std::string &errorOut) {
    if (!metalQueue || !srcMtlBuffer || !dstMtlBuffer || req.width <= 0 || req.height <= 0) {
        errorOut = "Invalid Metal buffer arguments for Vogel OFX render.";
        return false;
    }
    if (srcRowBytes <= 0 || dstRowBytes <= 0) {
        errorOut = "Negative or zero Metal row stride is not supported on Vogel OFX.";
        return false;
    }

    std::lock_guard<std::mutex> renderLock(sharedContext().renderMu);
    ff_stream_desc_t desc{};
    std::string stockHold, printHold;
    const ff_pixel_format_t metalFmt = (req.paperID == "cineon-log") ? FF_FMT_RGBA32_FLOAT : FF_FMT_RGBA16_FLOAT;
    if (!impl_->ensurePrepared(resourcesPath, metalFmt, req, desc, stockHold, printHold, errorOut)) {
        return false;
    }

    ff_ofx_metal_buffer_io_t io{};
    io.external_mtl_queue = metalQueue;
    io.src_mtl_buffer = srcMtlBuffer;
    io.src_row_stride_bytes = static_cast<uint32_t>(srcRowBytes);
    io.dst_mtl_buffer = dstMtlBuffer;
    io.dst_row_stride_bytes = static_cast<uint32_t>(dstRowBytes);
    io.flip_y = 1;
    if (req.cameraInput >= 0 && req.cameraCurve >= 0) {
        io.input_transfer_mode = 10u + static_cast<uint32_t>(req.cameraCurve);
        io.input_mat3x3 = req.cameraToWorking;
    } else {
        io.input_transfer_mode = transferModeFor(req.inputEncoding);
        io.input_mat3x3 = req.inputTransform.toWorking;
    }
    io.output_transfer_mode = transferModeFor(req.outputEncoding);
    io.output_mat3x3 = req.outputTransform.fromWorking;
    io.wait_for_completion = waitForCompletion ? 1 : 0;

    ff_stream_frame_result_t frameRes{};
    ff_status_t st = ff_stream_render_metal_buffers(impl_->stream, &io, &desc, &frameRes);
    if (st != FF_OK) {
        errorOut = "Vogel Metal OFX render failed: " + lastCapiError("unknown");
        return false;
    }
    return true;
}

bool VogelOfxSession::renderCpu(const std::string &resourcesPath,
                                const float *srcPixels,
                                int srcRowBytes,
                                float *dstPixels,
                                int dstRowBytes,
                                const VogelOfxRequest &req,
                                std::string &errorOut) {
    if (!srcPixels || !dstPixels || req.width <= 0 || req.height <= 0) {
        errorOut = "Invalid CPU pixel buffer arguments for Vogel OFX render.";
        return false;
    }

    std::lock_guard<std::mutex> renderLock(sharedContext().renderMu);
    ff_stream_desc_t desc{};
    std::string stockHold, printHold;
    if (!impl_->ensurePrepared(resourcesPath, FF_FMT_RGBA32_FLOAT, req, desc, stockHold, printHold, errorOut)) {
        return false;
    }

    const size_t pixelsCount = static_cast<size_t>(req.width) * static_cast<size_t>(req.height);
    impl_->cpuWork.resize(pixelsCount * 4u);

    // Decode OFX bottom-up rows into top-down linear Rec.2020 RGBA32Float.
    for (int y = 0; y < req.height; ++y) {
        const int srcY = req.height - 1 - y;
        const auto *srcRow = reinterpret_cast<const float *>(
            reinterpret_cast<const uint8_t *>(srcPixels) + static_cast<ptrdiff_t>(srcY) * srcRowBytes);
        float *dstRow = impl_->cpuWork.data() + static_cast<size_t>(y) * static_cast<size_t>(req.width) * 4u;
        if (req.cameraInput >= 0) {
            (void)fotufilm_bridge_decode_camera(req.cameraInput, srcRow, dstRow, req.width,
                                                req.premultiplied ? 1 : 0);
        } else {
            decodePixels(req.inputEncoding, req.inputTransform, srcRow, dstRow, req.width, req.premultiplied, false);
        }
    }

    ff_host_buffer_view_t inView{};
    inView.data = impl_->cpuWork.data();
    inView.width = static_cast<uint32_t>(req.width);
    inView.height = static_cast<uint32_t>(req.height);
    inView.row_stride_bytes = static_cast<uint32_t>(req.width * 16);
    inView.pixel_format = FF_FMT_RGBA32_FLOAT;
    inView.color_space = 0;

    ff_surface_t inSurf = nullptr;
    ff_status_t st = ff_surface_upload_host(impl_->ctx, &inView, &inSurf);
    if (st != FF_OK || !inSurf) {
        errorOut = "Vogel CPU-OFX upload failed: " + lastCapiError("unknown");
        return false;
    }

    if (!impl_->cpuOutSurface || impl_->cpuOutW != req.width || impl_->cpuOutH != req.height) {
        if (impl_->cpuOutSurface) {
            ff_surface_destroy(impl_->ctx, impl_->cpuOutSurface);
            impl_->cpuOutSurface = nullptr;
        }
        uint32_t usage = FF_USAGE_RENDER_TARGET | FF_USAGE_COPY_SRC | FF_USAGE_SAMPLED;
        st = ff_surface_create(impl_->ctx, static_cast<uint32_t>(req.width), static_cast<uint32_t>(req.height),
                               FF_FMT_RGBA32_FLOAT, usage, &impl_->cpuOutSurface);
        if (st != FF_OK || !impl_->cpuOutSurface) {
            ff_surface_destroy(impl_->ctx, inSurf);
            errorOut = "Vogel CPU-OFX output surface allocation failed: " + lastCapiError("unknown");
            return false;
        }
        impl_->cpuOutW = req.width;
        impl_->cpuOutH = req.height;
    }

    ff_stream_frame_result_t frameRes{};
    st = ff_stream_render(impl_->stream, inSurf, &desc, impl_->cpuOutSurface, &frameRes);
    ff_surface_destroy(impl_->ctx, inSurf);
    if (st != FF_OK) {
        errorOut = "Vogel CPU-OFX render failed: " + lastCapiError("unknown");
        return false;
    }

    ff_host_buffer_view_t outView{};
    outView.data = impl_->cpuWork.data();
    outView.width = static_cast<uint32_t>(req.width);
    outView.height = static_cast<uint32_t>(req.height);
    outView.row_stride_bytes = static_cast<uint32_t>(req.width * 16);
    outView.pixel_format = FF_FMT_RGBA32_FLOAT;
    outView.color_space = 2;

    st = ff_surface_readback_host(impl_->ctx, impl_->cpuOutSurface, &outView);
    if (st != FF_OK) {
        errorOut = "Vogel CPU-OFX readback failed: " + lastCapiError("unknown");
        return false;
    }

    // Encode top-down linear Display P3 back into bottom-up OFX rows, preserving original input alpha (W4).
    for (int y = 0; y < req.height; ++y) {
        const int dstY = req.height - 1 - y;
        const auto *origRow = reinterpret_cast<const float *>(
            reinterpret_cast<const uint8_t *>(srcPixels) + static_cast<ptrdiff_t>(dstY) * srcRowBytes);
        float *workRow = impl_->cpuWork.data() + static_cast<size_t>(y) * static_cast<size_t>(req.width) * 4u;
        for (int x = 0; x < req.width; ++x) {
            workRow[static_cast<size_t>(x) * 4u + 3u] = origRow[static_cast<size_t>(x) * 4u + 3u];
        }
        auto *dstRow = reinterpret_cast<float *>(
            reinterpret_cast<uint8_t *>(dstPixels) + static_cast<ptrdiff_t>(dstY) * dstRowBytes);
        encodePixels(req.outputEncoding, req.outputTransform, workRow, dstRow, req.width, req.premultiplied, req.fitGamut);
    }
    return true;
}

#else

struct VogelOfxSession::Impl {};
VogelOfxSession::VogelOfxSession() = default;
VogelOfxSession::~VogelOfxSession() = default;
bool VogelOfxSession::isCompiledIn() noexcept { return false; }
void VogelOfxSession::purge() {}
bool VogelOfxSession::renderMetal(const std::string &, void *, void *, int, void *, int, bool,
                                  const VogelOfxRequest &, std::string &errorOut) {
    errorOut = "Vogel engine is not compiled into this OFX build (no fallback to Halide).";
    return false;
}
bool VogelOfxSession::renderCpu(const std::string &, const float *, int, float *, int,
                                const VogelOfxRequest &, std::string &errorOut) {
    errorOut = "Vogel engine is not compiled into this OFX build (no fallback to Halide).";
    return false;
}

#endif

}  // namespace fotufilm
