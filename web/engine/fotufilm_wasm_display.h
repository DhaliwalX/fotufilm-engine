#pragma once
#include <emscripten/emscripten.h>
#include "display_rgba8.h"
#include "display_rgba16.h"

// From HalideRuntimeWebGPU.h, which this build's include path does not carry.
extern "C" const struct halide_device_interface_t *halide_webgpu_device_interface();

struct DisplayOutput {
    uint32_t *pixels;
    int32_t depth, p3, frame_width;
    // The material's SDR knee from the pack's output shoulder slot; negative is none.
    float shoulder_knee;
    // Draw the encoded frame into the page's canvas on the device (Module.fotufilmPresent) rather
    // than read it back; if that is not possible it is read back as before.
    bool present;
};

// Halide's WebGPU runtime: its context (the device the kernels ran on) and the handle a device
// buffer's `device` field points to (src/runtime/webgpu.cpp).
extern "C" int halide_webgpu_acquire_context(void *user_context, void **instance, void **adapter,
                                             void **device, void **staging, bool create);
extern "C" int halide_webgpu_release_context(void *user_context);
struct WebgpuBufferHandle {
    uint64_t offset;
    void *buffer;
};

EM_JS(int, fotufilm_present_js, (void *device, void *buffer, double offset, int32_t width,
                                 int32_t height), {
    var present = Module['fotufilmPresent'];
    if (!present) return -1;
    try {
        return present(WebGPU.getJsObject(device), WebGPU.getJsObject(buffer), offset, width,
                       height);
    } catch (e) {
        return -1;
    }
});

// Submits the kernels Halide has recorded without waiting for them: an upload submits the open batch
// first (queue writes land ahead of unsubmitted commands), and one word is the cheapest upload.
// halide_device_sync would also wait for the device, twice; the presenter's sample waits once.
static int submit_recorded_kernels() {
    static uint32_t word = 0;
    static halide_dimension_t dimension = {0, 1, 1, 0};
    static halide_buffer_t flush = {};
    if (!flush.host) {
        flush.host = reinterpret_cast<uint8_t *>(&word);
        flush.type = halide_type_t(halide_type_uint, 32);
        flush.dimensions = 1;
        flush.dim = &dimension;
    }
    flush.flags |= halide_buffer_flag_host_dirty;
    return halide_copy_to_device(nullptr, &flush, halide_webgpu_device_interface());
}

// Hands the encoded frame, still on the device, to the page's canvas: the kernels are submitted
// first, so the draw that follows them on the queue reads their result.
static int present_display(halide_buffer_t *output, int32_t width, int32_t height) {
    int status = submit_recorded_kernels();
    if (status) return status;
    void *instance = nullptr, *adapter = nullptr, *device = nullptr, *staging = nullptr;
    if (halide_webgpu_acquire_context(nullptr, &instance, &adapter, &device, &staging, false)
        || !device) {
        return -1;
    }
    const auto *handle = reinterpret_cast<const WebgpuBufferHandle *>(output->device);
    status = handle ? fotufilm_present_js(device, handle->buffer, double(handle->offset), width,
                                          height)
                    : -1;
    halide_webgpu_release_context(nullptr);
    return status;
}

// The source remains device-dirty, so Halide binds the film's existing buffer.
// Packed words are little-endian RGBA on WebAssembly, including RGBA16 TIFF data.
static int encode_display(halide_buffer_t *source, const DisplayOutput &display,
                          int32_t width, int32_t height, int32_t origin_x,
                          int32_t origin_y, uint32_t seed) {
    const int words = display.depth == 16 ? 2 : 1;
    halide_dimension_t dimensions[2] = {{0, width * words, 1, 0},
                                       {0, height, width * words, 0}};
    halide_buffer_t output = {};
    output.host = reinterpret_cast<uint8_t *>(display.pixels);
    output.type = halide_type_t(halide_type_uint, 32);
    output.dimensions = 2;
    output.dim = dimensions;
    const float knee = display.shoulder_knee < 0.0f ? 1.0f : display.shoulder_knee;
    int status = display.depth == 16
        ? display_rgba16(source, origin_x, origin_y, display.frame_width, display.p3, seed, knee,
                         &output)
        : display_rgba8(source, origin_x, origin_y, display.frame_width, display.p3, seed, knee,
                        &output);
    if (!status) {
        const bool presented = display.present && display.depth == 8
            && present_display(&output, width, height) == 0;
        if (!presented) status = halide_copy_to_host(nullptr, &output);
    }
    halide_device_free(nullptr, &output);
    return status;
}
