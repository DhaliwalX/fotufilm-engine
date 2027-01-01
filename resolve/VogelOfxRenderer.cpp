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

// The long edge a frame is reduced to for metering: several pixels for each cell of the meter's grid.
constexpr uint32_t kMeterEdge = 1024u;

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
    uint64_t preparedKey = 0;
    std::vector<float> cpuWork;
    std::vector<float> meterScene;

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
        preparedKey = 0;
        cpuWork.clear();
        cpuWork.shrink_to_fit();
    }

    // Describes the frame and prepares the stream for it. `readScene` fetches the frame's light where its
    // print is timed on it; the stream is prepared by then.
    template <typename ReadScene>
    bool describe(const std::string &resourcesPath,
                  ff_pixel_format_t targetFormat,
                  const VogelOfxRequest &req,
                  ff_stream_desc_t &desc,
                  char (&printID)[64],
                  ReadScene &&readScene,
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
        if (req.stockID.empty() || !ff_pack_has_stock(ctx, req.stockID.c_str())) {
            errorOut = "Film stock '" + req.stockID + "' is not in the Vogel pack (no fallback to Halide).";
            return false;
        }

        uint64_t key = 0;
        auto read = [&](const float *scene, int sceneWidth, int sceneHeight) {
            const int32_t described = fotufilm_bridge_vogel_frame(
                req.stock, req.format, req.paper, req.parameters, req.width, req.height, req.seed,
                req.frameIndex, scene, sceneWidth, sceneHeight, &desc, printID, sizeof(printID), &key);
            desc.stock_id = req.stockID.c_str();
            desc.print_id = printID[0] ? printID : nullptr;
            desc.ofx_premultiplied = req.premultiplied ? 1 : 0;
            desc.ofx_fit_gamut = req.fitGamut ? 1 : 0;
            return described;
        };
        int32_t described = read(nullptr, 0, 0);
        if (described == 0) {
            errorOut = "the engine could not read this frame's settings";
            return false;
        }
        const bool isPrint = desc.medium == FF_MEDIUM_TRANSMISSION_PRINT;
        if (desc.print_id && !(isPrint ? ff_pack_has_print(ctx, printID) : ff_pack_has_paper(ctx, printID))) {
            errorOut = std::string(isPrint ? "Print stock '" : "Paper '") + printID
                + "' missing from Vogel pack (no fallback to Halide).";
            return false;
        }
        const bool sized = preparedW == req.width && preparedH == req.height && preparedFmt == targetFormat;
        if (described == 2) {
            int sceneWidth = 0, sceneHeight = 0;
            if (!sized && !prepare(targetFormat, req, desc, key, errorOut)) return false;
            if (!readScene(desc, sceneWidth, sceneHeight)) {
                errorOut = "Vogel could not meter the frame: " + lastCapiError("unknown");
                return false;
            }
            described = read(meterScene.data(), sceneWidth, sceneHeight);
            if (described != 1) {
                errorOut = "the engine could not time the print on this frame";
                return false;
            }
        }
        if (preparedW == req.width && preparedH == req.height && preparedFmt == targetFormat && preparedKey == key) {
            return true;
        }
        return prepare(targetFormat, req, desc, key, errorOut);
    }

    bool prepare(ff_pixel_format_t targetFormat, const VogelOfxRequest &req, const ff_stream_desc_t &desc,
                 uint64_t key, std::string &errorOut) {
        preparedW = preparedH = 0;
        const ff_status_t st = ff_stream_prepare(stream, static_cast<uint32_t>(req.width),
                                                 static_cast<uint32_t>(req.height), targetFormat, &desc);
        if (st != FF_OK) {
            errorOut = "Vogel StreamSession prepare failed: " + lastCapiError("unknown");
            return false;
        }
        preparedW = req.width;
        preparedH = req.height;
        preparedFmt = targetFormat;
        preparedKey = key;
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

    std::lock_guard<std::mutex> renderLock(sharedContext().renderMu);
    ff_stream_desc_t desc{};
    char printID[64] = {};
    auto readScene = [&](const ff_stream_desc_t &d, int &w, int &h) {
        uint32_t sw = 0, sh = 0;
        impl_->meterScene.resize(static_cast<size_t>(kMeterEdge) * kMeterEdge * 4u);
        if (ff_stream_read_metal_scene(impl_->stream, &io, &d, kMeterEdge, impl_->meterScene.data(),
                                       kMeterEdge * kMeterEdge, &sw, &sh) != FF_OK) return false;
        w = static_cast<int>(sw);
        h = static_cast<int>(sh);
        return true;
    };
    const bool exact = req.codeValues || req.writesDensity || req.scenePrimaries;
    if (!impl_->describe(resourcesPath, exact ? FF_FMT_RGBA32_FLOAT : FF_FMT_RGBA16_FLOAT, req, desc,
                         printID, readScene, errorOut)) {
        return false;
    }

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

    const size_t pixelsCount = static_cast<size_t>(req.width) * static_cast<size_t>(req.height);
    impl_->cpuWork.resize(pixelsCount * 4u);

    // Decode OFX bottom-up rows into top-down linear Rec.2020 RGBA32Float.
    for (int y = 0; y < req.height; ++y) {
        const int srcY = req.height - 1 - y;
        const auto *srcRow = reinterpret_cast<const float *>(
            reinterpret_cast<const uint8_t *>(srcPixels) + static_cast<ptrdiff_t>(srcY) * srcRowBytes);
        float *dstRow = impl_->cpuWork.data() + static_cast<size_t>(y) * static_cast<size_t>(req.width) * 4u;
        if (req.readsDensity) {
            std::memcpy(dstRow, srcRow, static_cast<size_t>(req.width) * 4u * sizeof(float));
        } else if (req.cameraInput >= 0) {
            (void)fotufilm_bridge_decode_camera(req.cameraInput, srcRow, dstRow, req.width,
                                                req.premultiplied ? 1 : 0);
        } else {
            decodePixels(req.inputEncoding, req.inputTransform, srcRow, dstRow, req.width, req.premultiplied, false);
        }
    }

    std::lock_guard<std::mutex> renderLock(sharedContext().renderMu);
    ff_stream_desc_t desc{};
    char printID[64] = {};
    auto readScene = [&](const ff_stream_desc_t &, int &w, int &h) {
        impl_->meterScene = impl_->cpuWork;
        w = req.width;
        h = req.height;
        return true;
    };
    if (!impl_->describe(resourcesPath, FF_FMT_RGBA32_FLOAT, req, desc, printID, readScene, errorOut)) {
        return false;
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
        if (req.writesDensity) {
            std::memcpy(dstRow, workRow, static_cast<size_t>(req.width) * 4u * sizeof(float));
        } else {
            encodePixels(req.outputEncoding, req.outputTransform, workRow, dstRow, req.width, req.premultiplied, req.fitGamut);
        }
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
