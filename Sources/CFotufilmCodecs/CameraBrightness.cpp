// Camera Brightness measurement for portable LibRaw hosts (Linux, Windows, Android): measures
// how many stops to raise an already-decoded linear Rec. 2020 camera RAW so its midtones match
// the camera's own embedded preview, using the exact same canonical inverse-OOTF weighted
// multi-quantile algorithm as Apple hosts (`RawDecode.cameraBrightnessEV`).
// Apple platforms decode and encode through ImageIO; this target builds empty there unless
// built explicitly for portable codec parity tests (`FFC_PORTABLE_CODECS`).
#if !defined(__APPLE__) || defined(FFC_PORTABLE_CODECS)
#include "Codecs.hpp"

#if __has_include(<libraw/libraw.h>)
#include <libraw/libraw.h>
#else
#include <libraw.h>
#endif

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <memory>
#include <utility>
#include <vector>

namespace ffc {
namespace {

constexpr uint32_t kSampleEdge = 256;
constexpr float kTypicalDngEV = 0.88f;
// Non-DNG vendor RAWs in LibRaw omit Apple's hidden ~+0.30 EV per-camera baseline offset, so
// when no embedded preview is available, 1.18 EV matches Apple's typical rendered brightness.
constexpr float kTypicalVendorRawEV = 1.18f;
constexpr float kMinEV = -1.5f;
constexpr float kMaxEV = 2.5f;

// CIE Y weights for linear Rec. 2020 (identical to ColorScience.luminanceWeights).
constexpr float kLumaR = 0.2627002f;
constexpr float kLumaG = 0.6779981f;
constexpr float kLumaB = 0.0593017f;

inline float inverseCameraOOTF(float y) {
    constexpr float m = 0.18f;
    constexpr float invGamma = 1.0f / 1.30f;
    const float clamped = std::min(std::max(y, 1e-5f), 0.999f);
    const float ratio = (clamped * (1.0f - m)) / (m * (1.0f - clamped));
    return m * std::pow(ratio, invGamma);
}

std::vector<float> sampleLuminances(const float *rgba, uint32_t width, uint32_t height,
                                    uint32_t maxEdge, bool stripBorders) {
    if (!rgba || width == 0 || height == 0) return {};
    uint32_t top = 0, bottom = height - 1, left = 0, right = width - 1;
    if (stripBorders && width >= 16 && height >= 16) {
        constexpr float kThresh = 0.001f;
        auto rowHasContent = [&](uint32_t y) {
            const float *row = rgba + size_t(y) * width * 4;
            for (uint32_t x = 0; x < width; ++x) {
                const float *p = row + size_t(x) * 4;
                if (std::max({p[0], p[1], p[2]}) > kThresh) return true;
            }
            return false;
        };
        auto colHasContent = [&](uint32_t x) {
            for (uint32_t y = top; y <= bottom; ++y) {
                const float *p = rgba + (size_t(y) * width + x) * 4;
                if (std::max({p[0], p[1], p[2]}) > kThresh) return true;
            }
            return false;
        };
        while (top < height / 4 && !rowHasContent(top)) ++top;
        while (bottom > height * 3 / 4 && !rowHasContent(bottom)) --bottom;
        while (left < width / 4 && !colHasContent(left)) ++left;
        while (right > width * 3 / 4 && !colHasContent(right)) --right;
    }
    const uint32_t cw = right - left + 1;
    const uint32_t ch = bottom - top + 1;
    const uint32_t longEdge = std::max(cw, ch);
    const uint32_t target = std::max<uint32_t>(1, maxEdge);
    const uint32_t sw = longEdge > target
        ? std::max<uint32_t>(1, (cw * target + longEdge / 2) / longEdge) : cw;
    const uint32_t sh = longEdge > target
        ? std::max<uint32_t>(1, (ch * target + longEdge / 2) / longEdge) : ch;
    std::vector<float> out(size_t(sw) * sh, 1e-6f);
    for (uint32_t gy = 0; gy < sh; ++gy) {
        const uint32_t y0 = top + (gy * ch) / sh;
        const uint32_t y1 = std::max(y0 + 1, top + ((gy + 1) * ch) / sh);
        const uint32_t sy = std::max<uint32_t>(1, (y1 - y0) / 6);
        for (uint32_t gx = 0; gx < sw; ++gx) {
            const uint32_t x0 = left + (gx * cw) / sw;
            const uint32_t x1 = std::max(x0 + 1, left + ((gx + 1) * cw) / sw);
            const uint32_t sx = std::max<uint32_t>(1, (x1 - x0) / 6);
            float sum = 0.0f;
            int count = 0;
            for (uint32_t y = y0; y < y1; y += sy) {
                const float *row = rgba + size_t(y) * width * 4;
                for (uint32_t x = x0; x < x1; x += sx) {
                    const float *p = row + size_t(x) * 4;
                    const float luma = kLumaR * p[0] + kLumaG * p[1] + kLumaB * p[2];
                    if (std::isfinite(luma)) {
                        sum += luma;
                        ++count;
                    }
                }
            }
            if (count > 0) {
                out[size_t(gy) * sw + gx] = std::max(sum / float(count), 1e-6f);
            }
        }
    }
    return out;
}

float weightedMedian(std::vector<std::pair<float, float>> &items) {
    std::sort(items.begin(), items.end(),
              [](const auto &a, const auto &b) { return a.first < b.first; });
    float total = 0.0f;
    for (const auto &it : items) total += it.second;
    if (!(total > 0.0f)) return 0.0f;
    const float half = total * 0.5f;
    float acc = 0.0f;
    for (const auto &it : items) {
        acc += it.second;
        if (acc >= half) return it.first;
    }
    return items.back().first;
}

bool estimateCameraBrightness(std::vector<float> linear, std::vector<float> camera,
                              bool isLinearDNG, float &evOut) {
    if (linear.size() < 256 || camera.size() < 256) return false;
    std::sort(linear.begin(), linear.end());
    std::sort(camera.begin(), camera.end());

    constexpr int kSteps = 48;
    constexpr float kMidGrey = 0.18f;
    constexpr float kSigma = 0.85f;

    std::vector<float> rawDiffs;
    rawDiffs.reserve(kSteps);
    std::vector<std::pair<float, float>> samples;
    samples.reserve(kSteps);

    for (int i = 0; i < kSteps; ++i) {
        const float q = 0.03f + 0.94f * float(i) / float(kSteps - 1);
        const size_t li = std::min(linear.size() - 1, size_t(q * float(linear.size() - 1)));
        const size_t ci = std::min(camera.size() - 1, size_t(q * float(camera.size() - 1)));
        const float lin = linear[li];
        const float cam = camera[ci];
        if (!std::isfinite(lin) || !std::isfinite(cam) || lin <= 1e-4f) continue;
        if (cam >= 0.015f && cam <= 0.88f) {
            rawDiffs.push_back(std::log2(cam / lin));
        }
        if (cam < 0.012f || cam > 0.82f) continue;
        const float sceneFromCam = inverseCameraOOTF(cam);
        const float stops = std::log2(sceneFromCam / lin);
        if (!std::isfinite(stops)) continue;
        const float dist = std::log2(cam / kMidGrey);
        const float midWeight = std::exp(-0.5f * (dist / kSigma) * (dist / kSigma));
        const float edgeWeight = std::min(1.0f, std::min(q / 0.06f, (1.0f - q) / 0.06f));
        samples.emplace_back(stops, std::max(midWeight * edgeWeight, 1e-4f));
    }

    if (rawDiffs.size() >= 8) {
        std::sort(rawDiffs.begin(), rawDiffs.end());
        const float medRaw = rawDiffs[rawDiffs.size() / 2];
        std::vector<float> absDev(rawDiffs.size());
        for (size_t i = 0; i < rawDiffs.size(); ++i) absDev[i] = std::fabs(rawDiffs[i] - medRaw);
        std::sort(absDev.begin(), absDev.end());
        const float madRaw = absDev[absDev.size() / 2];
        if (std::fabs(medRaw) < 0.08f && madRaw < 0.05f) {
            if (isLinearDNG) {
                evOut = 0.0f;
                return true;
            }
            return false;
        }
    }

    if (samples.size() < 4) return false;
    const float med = weightedMedian(samples);
    std::vector<std::pair<float, float>> devs;
    devs.reserve(samples.size());
    for (const auto &s : samples) devs.emplace_back(std::fabs(s.first - med), s.second);
    const float mad = weightedMedian(devs);
    if (mad > 0.65f || med < kMinEV || med > kMaxEV) return false;
    evOut = med;
    return true;
}

bool decodeEmbeddedPreview(const std::string &path, Raster &raster, bool &isDNG,
                           bool &isNonAppleLinearDNG) {
    isDNG = false;
    isNonAppleLinearDNG = false;
    auto raw = std::make_unique<LibRaw>(0);
    if (raw->open_file(path.c_str()) != LIBRAW_SUCCESS) return false;
    const auto &data = raw->imgdata;
    isDNG = data.idata.dng_version != 0;
    const bool isApple = std::strncmp(data.idata.make, "Apple", 5) == 0
        || std::strncmp(data.idata.make, "APPLE", 5) == 0;
    // LibRaw sets filters == 0 for non-CFA Linear Raw DNGs (such as Lightroom Linear DNGs).
    isNonAppleLinearDNG = isDNG && !isApple && data.idata.filters == 0;

    // Prefer the smallest embedded JPEG/bitmap preview >= 512 px, else the largest available.
    constexpr uint32_t kMinEdge = kSampleEdge * 2;
    int chosen = -1;
    uint32_t chosenEdge = 0;
    const auto &list = data.thumbs_list;
    for (int i = 0; i < std::min(list.thumbcount, LIBRAW_THUMBNAIL_MAXCOUNT); ++i) {
        const auto &item = list.thumblist[i];
        if (item.tformat != LIBRAW_INTERNAL_THUMBNAIL_JPEG
            && item.tformat != LIBRAW_INTERNAL_THUMBNAIL_PPM)
            continue;
        const uint32_t edge = std::max<uint32_t>(item.twidth, item.theight) ?: UINT16_MAX;
        const bool reaches = edge >= kMinEdge;
        const bool chosenReaches = chosenEdge >= kMinEdge;
        if (chosen < 0 || (reaches && (!chosenReaches || edge < chosenEdge))
            || (!reaches && !chosenReaches && edge > chosenEdge)) {
            chosen = i;
            chosenEdge = edge;
        }
    }
    if ((chosen >= 0 ? raw->unpack_thumb_ex(chosen) : raw->unpack_thumb()) != LIBRAW_SUCCESS)
        return false;
    const libraw_thumbnail_t &thumb = data.thumbnail;
    if (!thumb.thumb || !thumb.tlength) return false;
    if (thumb.tformat == LIBRAW_THUMBNAIL_JPEG) {
        raster = decodeJPEGReduced(reinterpret_cast<const uint8_t *>(thumb.thumb), thumb.tlength,
                                   kMinEdge);
    } else if (thumb.tformat == LIBRAW_THUMBNAIL_BITMAP
               && (thumb.tcolors == 1 || thumb.tcolors == 3)
               && size_t(thumb.twidth) * thumb.theight * thumb.tcolors <= thumb.tlength) {
        raster.width = thumb.twidth;
        raster.height = thumb.theight;
        raster.channels = thumb.tcolors;
        raster.samples = Samples::U8;
        raster.data.assign(thumb.thumb,
                           thumb.thumb + size_t(thumb.twidth) * thumb.theight * thumb.tcolors);
    } else {
        return false;
    }
    return raster.width > 0 && raster.height > 0;
}

} // namespace
} // namespace ffc

extern "C" int32_t ffc_raw_camera_brightness(const char *path, const float *linear_rec2020_rgba,
                                             uint32_t width, uint32_t height, float *ev_out,
                                             char *error, size_t error_size) {
    if (error && error_size) error[0] = 0;
    if (!ev_out) return 1;
    *ev_out = ffc::kTypicalDngEV;
    if (!path || !linear_rec2020_rgba || width == 0 || height == 0) return 0;
    try {
        ffc::Raster preview;
        bool isDNG = false;
        bool isNonAppleLinearDNG = false;
        const bool hasPreview = ffc::decodeEmbeddedPreview(path, preview, isDNG,
                                                           isNonAppleLinearDNG);
        const float fallback = isDNG ? ffc::kTypicalDngEV : ffc::kTypicalVendorRawEV;
        *ev_out = fallback;
        if (!hasPreview) return 0;

        // Convert embedded preview (honoring embedded ICC / Adobe RGB / Display P3 / sRGB) to
        // linear Rec. 2020 RGBA floats via lcms2, matching Core Image's color-managed decode.
        const std::vector<float> previewLinear = ffc::sceneLinear(preview, false);
        if (previewLinear.size() < size_t(preview.width) * preview.height * 4) return 0;

        auto camLuma = ffc::sampleLuminances(previewLinear.data(), preview.width, preview.height,
                                             ffc::kSampleEdge, true);
        auto linLuma = ffc::sampleLuminances(linear_rec2020_rgba, width, height,
                                             ffc::kSampleEdge, false);
        float measured = fallback;
        if (ffc::estimateCameraBrightness(std::move(linLuma), std::move(camLuma),
                                          isNonAppleLinearDNG, measured)) {
            *ev_out = measured;
        }
        return 0;
    } catch (const std::exception &failure) {
        if (error && error_size) ffc::copyString(error, error_size, failure.what());
        return 0;
    } catch (...) {
        return 0;
    }
}

#endif
