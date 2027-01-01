#ifndef FOTUFILM_VOGEL_OFX_RENDERER_H
#define FOTUFILM_VOGEL_OFX_RENDERER_H

#include <cstdint>
#include <memory>
#include <string>

#include "WorkingSpace.h"

namespace fotufilm {

struct VogelOfxRequest {
    std::string stockID;
    // The panel: what `fotufilm_bridge_vogel_frame` reads the film, the print and the lens from.
    int stock = 0;
    int format = 0;
    int paper = 0;
    const float *parameters = nullptr;
    uint32_t seed = 0;
    uint64_t frameIndex = 0;

    int width = 0;
    int height = 0;

    Encoding inputEncoding = Encoding::DaVinciIntermediate;
    Encoding outputEncoding = Encoding::DaVinciIntermediate;
    Transform inputTransform{};
    Transform outputTransform{};
    int cameraInput = -1;
    int cameraCurve = -1;
    float cameraToWorking[9] = {1, 0, 0, 0, 1, 0, 0, 0, 1};
    bool premultiplied = false;
    bool fitGamut = false;
    bool codeValues = false; // Cineon Log: printing density codes, which half floats cannot hold exactly
    bool readsDensity = false;  // Print Only: the frame is the developed negative, and is taken as it is
    bool writesDensity = false; // Negative Only: so is what it delivers
    bool scenePrimaries = false; // Texture Only: the frame itself comes back, in the light it arrived in
};

/// Per-OFX-instance Vogel GPU renderer backed by `FilmCAPI`.
/// Strict no-fallback contract: every failure returns false with a diagnostic in `errorOut`.
class __attribute__((visibility("hidden"))) VogelOfxSession {
public:
    VogelOfxSession();
    ~VogelOfxSession();

    VogelOfxSession(const VogelOfxSession &) = delete;
    VogelOfxSession &operator=(const VogelOfxSession &) = delete;

    static bool isCompiledIn() noexcept;

    /// Zero-copy Metal OFX render encoded onto Resolve's `metalQueue` in a single MTLCommandBuffer.
    bool renderMetal(const std::string &resourcesPath,
                     void *metalQueue,
                     void *srcMtlBuffer,
                     int srcRowBytes,
                     void *dstMtlBuffer,
                     int dstRowBytes,
                     bool waitForCompletion,
                     const VogelOfxRequest &req,
                     std::string &errorOut);

    /// Host-memory OFX render (uploads linear Rec.2020 to Vogel Metal GPU, renders, reads back).
    bool renderCpu(const std::string &resourcesPath,
                   const float *srcPixels,
                   int srcRowBytes,
                   float *dstPixels,
                   int dstRowBytes,
                   const VogelOfxRequest &req,
                   std::string &errorOut);

    void purge();

private:
    struct Impl;
    std::unique_ptr<Impl> impl_;
};

}  // namespace fotufilm

#endif  // FOTUFILM_VOGEL_OFX_RENDERER_H
