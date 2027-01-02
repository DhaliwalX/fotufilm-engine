// Portrait mode's part of the C interface (film_portrait.h).
#include "film/capi/film_portrait.h"

#include "film/portrait/depth_picture.hpp"
#include "film/portrait/portrait_renderer.hpp"

#include <algorithm>
#include <cstring>
#include <memory>
#include <string>

struct ff_taking_lens_s { film::portrait::TakingLens lens; };
struct ff_portrait_s {
    std::unique_ptr<film::compute::IGpuDevice> device;
    std::unique_ptr<film::portrait::PortraitRenderer> renderer;  // declared after the device it uses
};

namespace {
thread_local std::string g_error;
ff_status_t fail(ff_status_t code, std::string why) { g_error = std::move(why); return code; }
template <typename F> ff_status_t guarded(F&& f) {
    try { return f(); }
    catch (const std::bad_alloc&) { return fail(FF_ERR_INTERNAL, "Not enough memory for the picture."); }
    catch (const std::exception& e) { return fail(FF_ERR_INTERNAL, e.what()); }
    catch (...) { return fail(FF_ERR_INTERNAL, "Unknown failure."); }
}
}

extern "C" {

const char* ff_portrait_last_error(void) { return g_error.c_str(); }

ff_status_t ff_taking_lens_create(const char* json, size_t length, ff_taking_lens_t* out) {
    if (!json || !out) return fail(FF_ERR_INVALID_ARG, "A lens file is missing.");
    *out = nullptr;
    return guarded([&] {
        auto made = std::make_unique<ff_taking_lens_s>();
        std::string why;
        if (!film::portrait::TakingLens::parse({json, length}, made->lens, why)) return fail(FF_ERR_INVALID_ARG, why);
        *out = made.release();
        return FF_OK;
    });
}

void ff_taking_lens_destroy(ff_taking_lens_t lens) { delete lens; }

ff_status_t ff_taking_lens_info(ff_taking_lens_t lens, ff_taking_lens_info_t* out) {
    if (!lens || !out) return fail(FF_ERR_INVALID_ARG, "A lens is missing.");
    const auto& l = lens->lens;
    *out = {};
    std::strncpy(out->name, l.name().c_str(), sizeof out->name - 1);
    out->focal_length = float(l.focalLength()); out->max_aperture = float(l.maxAperture());
    out->frame_width = float(l.frameWidth()); out->frame_height = float(l.frameHeight());
    out->reflectance = float(l.reflectance());
    return FF_OK;
}

ff_status_t ff_portrait_create(ff_gpu_backend_t backend, const char* shader_dir, ff_portrait_t* out) {
    if (!shader_dir || !out) return fail(FF_ERR_INVALID_ARG, "The shader folder is missing.");
    *out = nullptr;
    return guarded([&] {
        auto made = std::make_unique<ff_portrait_s>();
#if defined(__APPLE__)
        if (backend == FF_GPU_METAL) made->device = film::compute::createMetalDevice(shader_dir);
#endif
#if defined(FILM_ENABLE_VULKAN)
        if (backend == FF_GPU_VULKAN) made->device = film::compute::createVulkanDevice(shader_dir);
#endif
        if (!made->device) return fail(FF_ERR_UNSUPPORTED, "No GPU here can render a portrait.");
        made->renderer = std::make_unique<film::portrait::PortraitRenderer>(*made->device);
        *out = made.release();
        return FF_OK;
    });
}

void ff_portrait_destroy(ff_portrait_t portrait) { delete portrait; }

ff_status_t ff_portrait_set_photo(ff_portrait_t portrait, const ff_portrait_photo_t* photo) {
    if (!portrait || !photo) return fail(FF_ERR_INVALID_ARG, "The photograph is missing.");
    return guarded([&] {
        film::portrait::PortraitPhoto p;
        p.layers = {photo->outline_rgba, int(photo->outline_width), int(photo->outline_height), photo->inverse_depth,
                    int(photo->depth_width), int(photo->depth_height), photo->matte,
                    double(photo->focal_over_width) * photo->outline_width, photo->pupil_radius, photo->edge_refinement};
        p.rgba = photo->rgba; p.width = int(photo->width); p.height = int(photo->height);
        std::string why;
        return portrait->renderer->setPhoto(p, why) ? FF_OK : fail(FF_ERR_GPU_FAILURE, why);
    });
}

ff_status_t ff_portrait_render(ff_portrait_t portrait, ff_taking_lens_t lens, const ff_portrait_settings_t* settings,
                               float* out_rgba, ff_portrait_progress_t progress, void* user, ff_portrait_result_t* out) {
    if (!portrait || !lens || !settings || !out_rgba) return fail(FF_ERR_INVALID_ARG, "A portrait render needs a lens and somewhere to go.");
    return guarded([&] {
        film::portrait::PortraitSettings s;
        s.f_number = settings->f_number; s.focus_metres = settings->focus_metres; s.flare = settings->flare;
        s.rays = int(settings->rays); s.width = int(settings->width); s.height = int(settings->height);
        s.part_x = int(settings->part_x); s.part_y = int(settings->part_y); s.part_width = int(settings->part_width); s.part_height = int(settings->part_height);
        film::portrait::PortraitResult r; std::string why;
        std::function<bool(double)> hear;
        if (progress) hear = [&](double part) { return progress(part, user) != 0; };
        if (!portrait->renderer->render(lens->lens, s, out_rgba, hear, r, why)) return fail(FF_ERR_GPU_FAILURE, why);
        if (out) *out = {float(r.gap), float(r.coverage), float(r.seconds), r.cancelled ? 1 : 0};
        return FF_OK;
    });
}

ff_status_t ff_portrait_depth_input(const float* rgba, uint32_t width, uint32_t height, uint32_t turns,
                                    uint32_t out_width, uint32_t out_height, float* out) {
    if (!rgba || !out || !width || !height || !out_width || !out_height) return fail(FF_ERR_INVALID_ARG, "The photograph is missing.");
    return guarded([&] {
        const auto made = film::portrait::depthInput(rgba, int(width), int(height), int(turns & 3), int(out_width), int(out_height));
        std::copy(made.begin(), made.end(), out);
        return FF_OK;
    });
}

ff_status_t ff_portrait_depth_crop_input(const float* rgba, uint32_t width, uint32_t height, uint32_t turns, uint32_t crop,
                                         uint32_t out_width, uint32_t out_height, float* out) {
    if (!rgba || !out || !width || !height || !out_width || !out_height || crop >= FF_PORTRAIT_DEPTH_CROPS) return fail(FF_ERR_INVALID_ARG, "The photograph is missing.");
    return guarded([&] {
        const auto made = film::portrait::depthInput(rgba, int(width), int(height), int(turns & 3), int(out_width), int(out_height), int(crop));
        std::copy(made.begin(), made.end(), out);
        return FF_OK;
    });
}

ff_status_t ff_portrait_merge_depth(const float* whole, const float* crops, uint32_t width, uint32_t height, float* out) {
    static_assert(FF_PORTRAIT_DEPTH_CROPS == film::portrait::kDepthCrops);
    if (!whole || !crops || !out || width < 2 || height < 2) return fail(FF_ERR_INVALID_ARG, "The depth is missing.");
    return guarded([&] {
        const auto made = film::portrait::mergeDepth(whole, crops, int(width), int(height));
        std::copy(made.begin(), made.end(), out);
        return FF_OK;
    });
}

ff_status_t ff_portrait_inverse_depth(const float* canonical, uint32_t width, uint32_t height, uint32_t turns,
                                      float focal_over_width, float* out) {
    if (!canonical || !out || !width || !height || !(focal_over_width > 0)) return fail(FF_ERR_INVALID_ARG, "The depth is missing.");
    return guarded([&] {
        const auto made = film::portrait::inverseDepth(canonical, int(width), int(height), int(turns & 3), focal_over_width);
        std::copy(made.begin(), made.end(), out);
        return FF_OK;
    });
}

ff_status_t ff_portrait_distance(ff_portrait_t portrait, float u, float v, float* out) {
    if (!portrait || !out || !portrait->renderer->hasPhoto()) return fail(FF_ERR_INVALID_ARG, "No photograph has been set.");
    const auto& r = *portrait->renderer;
    return guarded([&] { *out = float(film::portrait::distanceAt(r.distances(), r.distanceWidth(), r.distanceHeight(), u, v)); return FF_OK; });
}

ff_status_t ff_portrait_depth_picture(ff_portrait_t portrait, float focus_metres, float pupil_metres, ff_depth_colors_t colors, float* out) {
    if (!portrait || !out || !portrait->renderer->hasPhoto()) return fail(FF_ERR_INVALID_ARG, "No photograph has been set.");
    const auto& r = *portrait->renderer;
    return guarded([&] {
        film::portrait::depthPicture(r.distances(), r.distanceWidth(), r.distanceHeight(), r.focalOverWidth(), focus_metres, pupil_metres,
                                     film::portrait::DepthColors(colors), out);
        return FF_OK;
    });
}

} // extern "C"
