#ifndef FOTUFILM_VOGEL_OFX_RENDERER_H
#define FOTUFILM_VOGEL_OFX_RENDERER_H

#include <cstdint>
#include <memory>
#include <string>

#include "WorkingSpace.h"

namespace fotufilm {

struct VogelOfxRequest {
    std::string stockID;
    std::string formatID;
    std::string paperID;

    int width = 0;
    int height = 0;
    uint32_t seed = 0;
    uint64_t frameIndex = 0;

    float exposureEV = 0.0f;
    float temperatureKelvin = 6504.0f;
    float tint = 0.0f;
    float highlights = 0.0f;
    float shadows = 0.0f;
    float saturation = 1.0f;
    float vibrance = 0.0f;
    float grainScale = 1.0f;
    float halationScale = 1.0f;
    float couplerScale = 1.0f;
    float pushPullStops = 0.0f;
    float bleachBypass = 0.0f;
    float frameCoverage = 1.0f;
    float screenGrade = 2.0f;
    float screenExposureEV = 0.0f;
    int digitalReference = 2; // 0 = Reference Exposure, 1 = Graded Print, 2 = Auto Levels
    float screenCMY[3] = {0.0f, 0.0f, 0.0f};
    float printerLights[3] = {25.0f, 25.0f, 25.0f};
    // A simulated printer filtering an enlarged colour paper, which Print Colour switches on.
    bool printerProfileEnabled = false;
    float printerMagenta = 0.4f;
    float printerYellow = 0.5f;
    float printerLampKelvin = 0.0f; // 0 = the renderer's default enlarger lamp
    bool grainFrozen = false;
    int negativeViewingMode = 0; // 0 = off/default, 1 = lightBox, 2 = scanner

    // Extended physical controls from FotufilmBridgeSlots.h
    float sceneIlluminantKelvin = 0.0f; // 0 = stock native
    float printCorrection = 0.0f;
    float expiredYears = 0.0f;
    float shutterSeconds = 0.0f;
    float printLightValue = 0.0f; // 0 = medium ref, else Kelvin or choice index
    float flareScale = 0.0f;
    float emulsionGlowScale = 1.0f; // 1 = the stock's own scatter, 0 = off
    float filmSoftnessScale = 1.0f; // 1 = the stock's own emulsion blur, 0 = off
    float halationColour = 0.0f;
    float halationSpectrumStops[7] = {0, 0, 0, 0, 0, 0, 0}; // 400..700nm @ 50nm
    std::string lensFilterIDs[3];
    int lensMetering = 2; // 1 = none, 2 = TTL, 3 = filmSpeed
    int mottleOverride = 0; // 0 = stock default, 1 = custom
    float mottleShare = 0.0f;
    float filmGrainSize = 1.0f;
    float filmColourGrain = 1.0f;
    float filmLayerScale[3] = {1.0f, 1.0f, 1.0f};
    float filmScanSoftness = 1.0f;
    float couplerReach = 1.0f;
    float couplerSelf = 1.0f;
    float couplerRedGreen = 1.0f;
    float couplerGreenBlue = 1.0f;
    float fringeAmount = 0.0f;
    float fringeRadiusUM = 0.0f;
    int enlargerMode = 0; // 0 = diffuser, 1 = condenser
    float cameraPreflash = 0.0f;
    float printerPreflash = 0.0f;
    float labScanDodging = 1.0f;
    float labScanLook = 1.0f;
    float highlightDetail = 0.0f;
    float shadowDetail = 0.0f;

    Encoding inputEncoding = Encoding::DaVinciIntermediate;
    Encoding outputEncoding = Encoding::DaVinciIntermediate;
    Transform inputTransform{};
    Transform outputTransform{};
    int cameraInput = -1;
    int cameraCurve = -1;
    float cameraToWorking[9] = {1, 0, 0, 0, 1, 0, 0, 0, 1};
    bool premultiplied = false;
    bool fitGamut = false;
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
