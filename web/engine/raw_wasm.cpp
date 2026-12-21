#include <libraw/libraw.h>
#include <cstdint>
#include <cmath>
#include <memory>
#include <emscripten.h>

EM_JS(void, report_raw_progress, (const char *stage, int iteration, int expected), {
    if (globalThis.onRawProgress)
        globalThis.onRawProgress(UTF8ToString(stage), iteration, expected);
});

namespace {
std::unique_ptr<LibRaw> decoder;
libraw_processed_image_t *image = nullptr;
int status = 0;
float sceneScale = 1;
bool negativeCapture = false;
constexpr uint64_t maxPixels = 120000000;

int progress(void *, LibRaw_progress stage, int iteration, int expected) {
    const char *label = nullptr;
    switch (stage) {
        case LIBRAW_PROGRESS_OPEN: label = "Reading camera metadata"; break;
        case LIBRAW_PROGRESS_IDENTIFY: label = "Identifying camera and sensor"; break;
        case LIBRAW_PROGRESS_SIZE_ADJUST: label = "Reading sensor dimensions"; break;
        case LIBRAW_PROGRESS_LOAD_RAW: label = "Unpacking RAW sensor data"; break;
        case LIBRAW_PROGRESS_RAW2_IMAGE: label = "Preparing sensor pixels"; break;
        case LIBRAW_PROGRESS_REMOVE_ZEROES:
        case LIBRAW_PROGRESS_BAD_PIXELS: label = "Correcting sensor pixels"; break;
        case LIBRAW_PROGRESS_DARK_FRAME: label = "Subtracting dark frame"; break;
        case LIBRAW_PROGRESS_SCALE_COLORS: label = "Applying camera white balance"; break;
        case LIBRAW_PROGRESS_PRE_INTERPOLATE: label = "Preparing demosaic"; break;
        case LIBRAW_PROGRESS_FOVEON_INTERPOLATE:
        case LIBRAW_PROGRESS_INTERPOLATE: label = "Demosaicing sensor colors"; break;
        case LIBRAW_PROGRESS_MIX_GREEN: label = "Combining green channels"; break;
        case LIBRAW_PROGRESS_MEDIAN_FILTER: label = "Reducing color artifacts"; break;
        case LIBRAW_PROGRESS_HIGHLIGHTS: label = "Blending clipped highlights"; break;
        case LIBRAW_PROGRESS_FUJI_ROTATE:
        case LIBRAW_PROGRESS_FLIP: label = "Applying camera orientation"; break;
        case LIBRAW_PROGRESS_APPLY_PROFILE: label = "Applying camera color profile"; break;
        case LIBRAW_PROGRESS_CONVERT_RGB: label = "Converting to linear working color"; break;
        case LIBRAW_PROGRESS_STRETCH: label = "Correcting pixel aspect ratio"; break;
        default: break;
    }
    if (label) report_raw_progress(label, iteration, expected);
    return 0;
}
}

extern "C" {
void raw_close() {
    if (image) LibRaw::dcraw_clear_mem(image);
    image = nullptr;
    decoder.reset();
    sceneScale = 1;
    negativeCapture = false;
}
// A negative: no rendering of its own. An exposure of a trichromatic scan, also: the camera's
// daylight balance rather than the shot's, so its light keeps its colour, and each colour from its
// own photosites (half size).
static int open_capture(void *bytes, unsigned length, bool negative, bool exposure = false) {
    raw_close();
    negative = negative || exposure;
    negativeCapture = negative;
    decoder = std::make_unique<LibRaw>();
    decoder->set_progress_handler(progress, nullptr);
    decoder->imgdata.rawparams.max_raw_memory_mb = 768;
    auto &p = decoder->imgdata.params;
    p.output_color = 8; // Linear Rec.2020, the film engine's scene space.
    p.output_bps = 16;
    p.gamm[0] = p.gamm[1] = 1;
    p.no_auto_bright = 1;
    p.adjust_maximum_thr = 0; // Keep the camera's white level, not the frame's peak.
    p.use_camera_wb = exposure ? 0 : 1;
    p.use_camera_matrix = 1;
    p.half_size = exposure ? 1 : 0;
    // Repair chroma where sensor channels clip at different white-balance gains.
    // Unclip (1) leaves those unequal channels magenta after color conversion.
    p.highlight = negative ? 1 : 2; // Negative scans must not reconstruct film densities.
    if (negative) {
        p.exp_correc = 0;
        p.threshold = 0;
        p.med_passes = 0;
        p.fbdd_noiserd = 0;
        p.dcb_enhance_fl = 0;
    }
    p.user_qual = 3;
    p.user_flip = -1; // Apply the file's orientation exactly once.
    status = decoder->open_buffer(bytes, length);
    if (!status) {
        const auto &s = decoder->imgdata.sizes;
        if (!s.width || !s.height || uint64_t(s.width) * s.height > maxPixels
            || uint64_t(s.raw_width) * s.raw_height > maxPixels + 4000000)
            status = LIBRAW_TOO_BIG;
    }
    return status;
}
int raw_open(void *bytes, unsigned length) { return open_capture(bytes, length, false); }
int raw_open_negative(void *bytes, unsigned length) { return open_capture(bytes, length, true); }
int raw_open_exposure(void *bytes, unsigned length) { return open_capture(bytes, length, true, true); }
int raw_unpack() {
    return status = decoder ? decoder->unpack() : LIBRAW_OUT_OF_ORDER_CALL;
}
int raw_process() {
    if (!decoder) return status = LIBRAW_OUT_OF_ORDER_CALL;
    status = decoder->dcraw_process();
    if (!status) image = decoder->dcraw_make_mem_image(&status);
    if (!status && (!image || image->type != LIBRAW_IMAGE_BITMAP || image->bits != 16
        || (image->colors != 3 && image->colors != 1)
        || uint64_t(image->width) * image->height > maxPixels))
        status = LIBRAW_DATA_ERROR;
    if (!status) {
        const auto &color = decoder->imgdata.color;
        // LibRaw normalizes camera multipliers to their maximum to fit RGB16.
        // Restore the camera's green-channel exposure reference later, in float,
        // so daylight and tungsten white balance keep the same scene grey level.
        int reference = 1;
        for (int channel = 0; channel < 4; ++channel)
            if (decoder->imgdata.idata.cdesc[channel] == 'G') {
                reference = channel;
                break;
            }
        sceneScale = image->colors == 1 ? 1 : 1 / color.pre_mul[reference];
        const float baseline = color.dng_levels.baseline_exposure;
        // -999 is LibRaw's missing-value sentinel. Vendor RAWs need no guessed
        // baseline; honor the explicit DNG tag when the file supplies one.
        if (!negativeCapture && decoder->imgdata.idata.dng_version && baseline != -999.f)
            sceneScale *= std::exp2(baseline);
        if (!std::isfinite(sceneScale) || sceneScale <= 0)
            status = LIBRAW_DATA_ERROR;
    }
    return status;
}
unsigned raw_width() { return image ? image->width : 0; }
unsigned raw_height() { return image ? image->height : 0; }
unsigned raw_colors() { return image ? image->colors : 0; }
const char *raw_make() { return decoder ? decoder->imgdata.idata.make : ""; }
const char *raw_model() { return decoder ? decoder->imgdata.idata.model : ""; }
const char *raw_lens_model() { return decoder ? decoder->imgdata.lens.Lens : ""; }
const char *raw_lens_make() { return decoder ? decoder->imgdata.lens.LensMake : ""; }
float raw_focal_length() { return decoder ? decoder->imgdata.other.focal_len : 0; }
float raw_aperture() { return decoder ? decoder->imgdata.other.aperture : 0; }
unsigned raw_camera_channels() { return decoder ? decoder->imgdata.idata.colors : 0; }
float raw_camera_wb(unsigned channel) {
    return decoder && channel < 3 ? decoder->imgdata.color.cam_mul[channel] : 0;
}
float raw_camera_to_xyz(unsigned index) {
    if (!decoder || index >= 9) return 0;
    // Read before dcraw_process normalizes pre_mul. rgb_cam incorporates the
    // active DNG matrix/calibration, unlike cam_xyz (which may hold a fallback).
    constexpr float xyzRGB[3][3] = {
        {0.412453f, 0.357580f, 0.180423f},
        {0.212671f, 0.715160f, 0.072169f},
        {0.019334f, 0.119193f, 0.950227f}
    };
    const auto &color = decoder->imgdata.color;
    unsigned row = index / 3, column = index % 3;
    float value = 0;
    for (unsigned k = 0; k < 3; ++k)
        value += xyzRGB[row][k] * color.rgb_cam[k][column];
    return value * color.pre_mul[column];
}
float raw_scene_scale() { return sceneScale; }
void *raw_pixels() { return image ? image->data : nullptr; }
const char *raw_error() { return libraw_strerror(status); }
int raw_is_dng() { return decoder && decoder->imgdata.idata.dng_version != 0 ? 1 : 0; }
int raw_is_linear_dng() {
    if (!decoder || decoder->imgdata.idata.dng_version == 0) return 0;
    const char *make = decoder->imgdata.idata.make;
    const bool isApple = (make[0] == 'A' || make[0] == 'a') && (make[1] == 'p' || make[1] == 'P');
    return (!isApple && decoder->imgdata.idata.filters == 0) ? 1 : 0;
}
int raw_unpack_thumb() { return decoder ? decoder->unpack_thumb() : LIBRAW_OUT_OF_ORDER_CALL; }
int raw_thumb_format() { return decoder ? int(decoder->imgdata.thumbnail.tformat) : 0; }
void *raw_thumb_data() { return decoder ? decoder->imgdata.thumbnail.thumb : nullptr; }
unsigned raw_thumb_length() { return decoder ? decoder->imgdata.thumbnail.tlength : 0; }
}
