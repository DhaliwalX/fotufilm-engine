#ifndef FOTUFILM_GPU_FRAME_H
#define FOTUFILM_GPU_FRAME_H

/// A plug-in's frames on Linux's ahead-of-time kernels (FotufilmHalideLinux.cpp): decoded,
/// developed and encoded on the device, from host memory or from a host's own CUDA memory.
/// Every function returning a status returns 0 for success.

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// A plug-in's frame on Linux's ahead-of-time device: a pair of pictures, the scene light and the
/// developed frame, each with a packed, top-first RGBA float copy in host memory and one on the
/// device. A frame the device both decodes and develops keeps its scene there. `pinned` host
/// memory crosses to a CUDA device faster and costs more to allocate.
typedef struct fotufilm_gpu_frame fotufilm_gpu_frame;
fotufilm_gpu_frame *fotufilm_gpu_frame_create(int64_t pixels, int32_t pinned);
void fotufilm_gpu_frame_destroy(fotufilm_gpu_frame *frame);
float *fotufilm_gpu_frame_scene(fotufilm_gpu_frame *frame);
float *fotufilm_gpu_frame_developed(fotufilm_gpu_frame *frame);

/// An RGBA float picture in a host's own CUDA memory, as OFX hands one over: `address` is its
/// bottom row, and rows are `stride` pixels apart going up.
typedef struct {
    uint64_t address;
    int64_t stride;
} fotufilm_gpu_picture;

/// Decodes `source`, or the host copy of the developed picture when it is NULL, into the scene on
/// the device, as `fotufilm_halide_metal_decode_rows` does. `peak` and `repaired` take its report;
/// a NULL `peak` leaves the report unread and the device unwaited for.
int32_t fotufilm_gpu_frame_decode(
    fotufilm_gpu_frame *frame, const fotufilm_gpu_picture *source, int32_t width, int32_t height,
    const float *parameters, float *peak, int32_t *repaired);

/// `fotufilm_halide_metal_measure_tone_rows` over the scene.
int32_t fotufilm_gpu_frame_measure_tone(
    fotufilm_gpu_frame *frame, float *rows_out, int32_t grid_width, int32_t width, int32_t height,
    const float *configuration);

/// Brings a scene that is only on the device back to its host copy.
int32_t fotufilm_gpu_frame_read_scene(fotufilm_gpu_frame *frame, int32_t width, int32_t height);

/// Forgets the scene on the device: the next develop reads the host copy.
void fotufilm_gpu_frame_reset(fotufilm_gpu_frame *frame);

/// Develops `source`, or the frame's scene when it is NULL, into `output`, or the host copy of the
/// developed picture when that is NULL.
int32_t fotufilm_gpu_frame_develop(
    fotufilm_gpu_frame *frame, const fotufilm_gpu_picture *source,
    const fotufilm_gpu_picture *output, int32_t width, int32_t height,
    const float *configuration,
    const float *exposure_lut, const float *film_output_lut,
    const float *paper_output_lut, int32_t lut_dimension,
    uint64_t spectral_cache_id, int32_t feature_mask, uint32_t seed);

/// Whether the engine can take a host's CUDA pictures at all, and whether `address` is one. Neither
/// opens a Vulkan driver, so a host can be answered while it scans its plugins.
int32_t fotufilm_gpu_takes_host_pictures(void);
int32_t fotufilm_gpu_holds(uint64_t address);

/// Brackets the work of one render on the host's CUDA stream: the engine's work begins after what
/// the host has queued there, and what the host queues afterwards waits for it. With no stream the
/// end waits for the work itself.
void fotufilm_gpu_host_begin(void *stream);
void fotufilm_gpu_host_end(void *stream);

/// Moves `pixels` whole pixels between the host's CUDA memory and the CPU's, and waits.
int32_t fotufilm_gpu_host_read(uint64_t from, float *to, int64_t pixels);
int32_t fotufilm_gpu_host_write(const float *from, uint64_t to, int64_t pixels);

#ifdef __cplusplus
}
#endif

#endif
