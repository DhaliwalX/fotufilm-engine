// The Linux desktop's ahead-of-time kernels (tools/generate-halide-aot-linux.sh): the desktop
// graph compiled twice, for CUDA and for Vulkan, behind the CUDA entry points the JIT build offers.
// The device is chosen once, when the app first asks: CUDA where an NVIDIA driver answers, Vulkan
// on any other GPU (a discrete one first), a software Vulkan device when there is no GPU, and
// none otherwise.
// FOTUFILM_GPU_DEVICE=cuda, vulkan or cpu chooses instead.
//
// Android builds the same shim with FOTUFILM_HALIDE_ANDROID_AOT (tools/build-android-engine.sh):
// the Vulkan set alone (tools/generate-halide-aot-android.sh), with no CUDA to try first.
#if defined(FOTUFILM_HALIDE_ANDROID_AOT) && !defined(FOTUFILM_HALIDE_LINUX_AOT)
#define FOTUFILM_HALIDE_LINUX_AOT 1
#endif
#if defined(FOTUFILM_HALIDE_LINUX_AOT)
#if defined(FOTUFILM_HALIDE_ANDROID_AOT)
#define FOTUFILM_HALIDE_HAS_CUDA 0
#else
#define FOTUFILM_HALIDE_HAS_CUDA 1
#endif

#include "FotufilmAotFrame.h"
#include "fotufilm_aot_negative_cpu.h"
#include "fotufilm_aot_scan_prepare_cpu.h"
#include "fotufilm_aot_trichromatic_layer_cpu.h"
#include "fotufilm_aot_trichromatic_merge_cpu.h"
#include "FotufilmTrichromaticMeasure.h"
#include "fotufilm_aot_transport_cpu.h"
#include "fotufilm_aot_transport_scene_cpu.h"
#include "fotufilm_aot_transport_domain_cpu.h"
#include "TransportFrameAot.h"
#include "FotufilmTransport.h"
#include <HalideBuffer.h>
#if FOTUFILM_HALIDE_HAS_CUDA
#include "FotufilmLinuxCuda.h"
#endif
#include <HalideRuntimeVulkan.h>

#include "FotufilmGpuFrame.h"
#include "FotufilmHalide.h"
#include "FotufilmNegativeScan.h"
#include "FotufilmResolvedFrameParams.h"
#include "Pipeline/FilmTileStore.h"

#include <dlfcn.h>

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <iterator>
#include <mutex>
#include <optional>
#include <string>

using Halide::Runtime::Buffer;
using fotufilm::aot::AotVariant;
using fotufilm::aot::FrameFunction;

#if FOTUFILM_HALIDE_HAS_CUDA
#define FOTUFILM_AOT_DECLARE(variant_name, variant_mask)                                   \
    extern "C" int fotufilm_aot_cuda_##variant_name(FOTUFILM_AOT_FRAME_SIGNATURE);        \
    extern "C" int fotufilm_aot_vulkan_##variant_name(FOTUFILM_AOT_FRAME_SIGNATURE);
#else
#define FOTUFILM_AOT_DECLARE(variant_name, variant_mask)                                   \
    extern "C" int fotufilm_aot_vulkan_##variant_name(FOTUFILM_AOT_FRAME_SIGNATURE);
#endif
FOTUFILM_AOT_VARIANTS(FOTUFILM_AOT_DECLARE)
#undef FOTUFILM_AOT_DECLARE

#if FOTUFILM_HALIDE_HAS_CUDA
// The plug-in's own kernels (tools/generate_halide_linux.cpp).
#define FOTUFILM_AOT_DECLARE_PLUGIN(device)                                                   \
    extern "C" int fotufilm_aot_##device##_decode(                                            \
        halide_buffer_t *, halide_buffer_t *, int32_t, int32_t, int32_t, halide_buffer_t *,   \
        halide_buffer_t *);                                                                   \
    extern "C" int fotufilm_aot_##device##_decode_camera(                                     \
        halide_buffer_t *, halide_buffer_t *, halide_buffer_t *);                             \
    extern "C" int fotufilm_aot_##device##_measure_tone(                                      \
        halide_buffer_t *, halide_buffer_t *, halide_buffer_t *, int32_t, int32_t, int32_t,   \
        halide_buffer_t *);
FOTUFILM_AOT_DECLARE_PLUGIN(cuda)
FOTUFILM_AOT_DECLARE_PLUGIN(vulkan)
#undef FOTUFILM_AOT_DECLARE_PLUGIN
#endif

// Halide's Vulkan runtime defines this, as its CUDA one does; only the CUDA header declares it.
extern "C" int halide_vulkan_release_unused_device_allocations(void *user_context);

namespace {

constexpr int kLutDimension = 33;
constexpr int kLutValueCount = kLutDimension * kLutDimension * kLutDimension * 4;
/// The Vulkan graph reads its tables padded to this many entries (kLutVulkanPaddedCount).
constexpr int kLutVulkanPaddedCount = 147456;

enum Device : int32_t { kNone = 0, kCuda = 1, kVulkan = 2 };

#if FOTUFILM_HALIDE_HAS_CUDA
const AotVariant kCudaVariants[] = {
#define FOTUFILM_AOT_ENTRY(variant_name, variant_mask) \
    {(variant_mask), fotufilm_aot_cuda_##variant_name, #variant_name},
    FOTUFILM_AOT_VARIANTS(FOTUFILM_AOT_ENTRY)
#undef FOTUFILM_AOT_ENTRY
};
#endif
const AotVariant kVulkanVariants[] = {
#define FOTUFILM_AOT_ENTRY(variant_name, variant_mask) \
    {(variant_mask), fotufilm_aot_vulkan_##variant_name, #variant_name},
    FOTUFILM_AOT_VARIANTS(FOTUFILM_AOT_ENTRY)
#undef FOTUFILM_AOT_ENTRY
};

// Kernels report a failure and return its code; Halide's default handler would abort the app
// before the engine could fall back to the CPU.
void configure_error_handler() {
    static const auto previous = halide_set_error_handler([](void *, const char *message) {
        std::fprintf(stderr, "Fotufilm Halide Linux runtime error: %s\n", message);
    });
    (void)previous;
}

const halide_device_interface_t *interface_for(Device device) {
#if FOTUFILM_HALIDE_HAS_CUDA
    return device == kCuda ? halide_cuda_device_interface() : halide_vulkan_device_interface();
#else
    (void)device;
    return halide_vulkan_device_interface();
#endif
}

/// Whether the device takes a buffer: its driver loads, a device answers, and memory moves.
bool answers(Device device) {
    Buffer<float> probe(16);
    probe.fill(0.0f);
    probe.set_host_dirty();
    if (probe.copy_to_device(interface_for(device)) != 0) return false;
    probe.device_free();
    return true;
}

/// Which kind of Vulkan device to develop on, for Halide's runtime (HL_VK_DEVICE_TYPE): a discrete
/// GPU over an integrated one, as a laptop with both wants, and a software device (Mesa's
/// lavapipe) only when there is no GPU at all. Halide alone takes the first GPU it enumerates and
/// never a software one. Read through the loader directly, with only the fields it needs.
const char *preferred_vulkan_device_type() {
#if defined(FOTUFILM_HALIDE_ANDROID_AOT)
    // A phone has the one GPU.
    return nullptr;
#endif
    void *loader = dlopen("libvulkan.so.1", RTLD_NOW | RTLD_LOCAL);
    if (!loader) return nullptr;
    struct ApplicationInfo {
        int32_t type; const void *next; const char *name; uint32_t version;
        const char *engine; uint32_t engine_version; uint32_t api;
    };
    struct InstanceInfo {
        int32_t type; const void *next; uint32_t flags; const ApplicationInfo *application;
        uint32_t layers; const char *const *layer_names; uint32_t extensions;
        const char *const *extension_names;
    };
    using Create = int32_t (*)(const InstanceInfo *, const void *, void **);
    using Enumerate = int32_t (*)(void *, uint32_t *, void **);
    using Properties = void (*)(void *, void *);
    using Destroy = void (*)(void *, const void *);
    auto create = reinterpret_cast<Create>(dlsym(loader, "vkCreateInstance"));
    auto enumerate = reinterpret_cast<Enumerate>(dlsym(loader, "vkEnumeratePhysicalDevices"));
    auto properties = reinterpret_cast<Properties>(dlsym(loader, "vkGetPhysicalDeviceProperties"));
    auto destroy = reinterpret_cast<Destroy>(dlsym(loader, "vkDestroyInstance"));
    const char *type = nullptr;
    void *instance = nullptr;
    const ApplicationInfo application{0, nullptr, "Fotufilm", 1, "Fotufilm", 1, (1u << 22) | (2u << 12)};
    const InstanceInfo info{1, nullptr, 0, &application, 0, nullptr, 0, nullptr};
    if (create && enumerate && properties && destroy && create(&info, nullptr, &instance) == 0) {
        void *devices[16];
        uint32_t count = 16;
        if (enumerate(instance, &count, devices) >= 0) {
            bool discrete = false, integrated = false, software = false;
            for (uint32_t index = 0; index < count; ++index) {
                // VkPhysicalDeviceProperties: four uint32_t, then deviceType.
                alignas(8) unsigned char device[4096];
                properties(devices[index], device);
                int32_t kind;
                std::memcpy(&kind, device + 16, sizeof(kind));
                discrete |= kind == 2;
                integrated |= kind == 1;
                software |= kind == 4;
            }
            type = discrete ? "discrete-gpu" : integrated ? "integrated-gpu" : software ? "cpu" : nullptr;
        }
        destroy(instance, nullptr);
    }
    dlclose(loader);
    return type;
}

void release_device();

/// FOTUFILM_GPU_DEVICE, or empty when the engine chooses.
std::string wanted_device() {
    const char *setting = std::getenv("FOTUFILM_GPU_DEVICE");
    return setting ? setting : "";
}

/// Whether the engine develops on CUDA, asked of the NVIDIA driver alone: no Vulkan driver is
/// opened to answer. Resolve asks while it scans its plugins, and on an AMD card it refused the
/// plugin for opening one there (#495).
bool develops_on_cuda() {
#if FOTUFILM_HALIDE_HAS_CUDA
    static const bool cuda = [] {
        configure_error_handler();
        const std::string wanted = wanted_device();
        if (wanted == "cpu" || wanted == "vulkan") return false;
        fotufilm::LinuxCuda::shared();  // Moves the kernels to its context.
        return answers(kCuda);
    }();
    return cuda;
#else
    return false;
#endif
}

Device pick_device() {
    configure_error_handler();
    const std::string wanted = wanted_device();
    if (wanted == "cpu") return kNone;
    if (develops_on_cuda()) return kCuda;
#if FOTUFILM_HALIDE_HAS_CUDA
    if (wanted == "cuda") return kNone;
#endif
    if (!std::getenv("HL_VK_DEVICE_TYPE"))
        if (const char *type = preferred_vulkan_device_type())
            setenv("HL_VK_DEVICE_TYPE", type, 0);
    return answers(kVulkan) ? kVulkan : kNone;
}

Device chosen_device() {
    static const Device device = [] {
        const Device picked = pick_device();
        // Halide's runtime releases its Vulkan device from a library destructor, after the
        // driver may have finalised (NVIDIA's crashes there); exit handlers run before that.
        if (picked == kVulkan) std::atexit(release_device);
        // A frame's intermediates keep their device memory for the next frame of the same size,
        // rather than allocate and free it every frame. On CUDA they do in LinuxCuda's own pool.
        bool pooled = false;
#if FOTUFILM_HALIDE_HAS_CUDA
        pooled = picked == kCuda && fotufilm::LinuxCuda::shared().ready();
#endif
        if (picked != kNone && !pooled) halide_reuse_device_allocations(nullptr, true);
        return picked;
    }();
    return device;
}

/// The spectral tables, kept on the device between frames of one film.
struct State {
    std::mutex mutex;
    Buffer<float> exposure, film, paper;
    uint64_t identifier = 0;
    Buffer<float> configuration{FOTUFILM_FRAME_CONFIGURATION_COUNT};
    /// Set at exit once the device is released: a develop still running (the engine's warm-up)
    /// stops rather than use it.
    bool released = false;

    int ensure(Device device, const float *exposure_values, const float *film_values,
               const float *paper_values, int32_t dimension, uint64_t cache_id) {
        if (released || dimension != kLutDimension || !exposure_values || !film_values
            || !paper_values)
            return -1;
        if (identifier == cache_id && exposure.data() != nullptr) return 0;
        const int bound = device == kVulkan ? kLutVulkanPaddedCount : kLutValueCount;
        const halide_device_interface_t *interface = interface_for(device);
        int error = 0;
        for (auto [buffer, values] : {std::pair{&exposure, exposure_values},
                                      std::pair{&film, film_values},
                                      std::pair{&paper, paper_values}}) {
            *buffer = Buffer<float>(bound);
            std::memcpy(buffer->data(), values, kLutValueCount * sizeof(float));
            std::fill(buffer->data() + kLutValueCount, buffer->data() + bound, 0.0f);
            buffer->set_host_dirty();
            if (!error) error = buffer->copy_to_device(interface);
        }
        identifier = error ? 0 : cache_id;
        return error;
    }

    /// Frees the device copies; the next ensure uploads the tables again.
    void device_free() {
        for (Buffer<float> *buffer : {&exposure, &film, &paper, &configuration})
            buffer->device_free();
        identifier = 0;
    }
};

/// Never destroyed: a develop on another thread may still hold it while the process exits.
State &state() {
    static State &shared = *new State;
    return shared;
}

using FilmTileStore = fotufilm::BasicFilmTileStore<Buffer<float>>;

FilmTileStore &film_tile_store() {
    static FilmTileStore &store = []() -> FilmTileStore & {
        FilmTileStore &shared = FilmTileStore::shared();
        shared.upload_with([](Buffer<float> &tiles) {
            tiles.set_host_dirty();
            return tiles.copy_to_device(interface_for(chosen_device()));
        });
        return shared;
    }();
    return store;
}

void release_device() {
    {
        State &cache = state();
        std::lock_guard<std::mutex> lock(cache.mutex);
        cache.device_free();
        cache.released = true;
    }
    film_tile_store().device_free();
    halide_device_release(nullptr, interface_for(chosen_device()));
}

bool valid_flare_mean(const float *configuration, int32_t feature_mask) {
    if ((feature_mask & FOTUFILM_FRAME_DONOR_LAYER) != 0
        && (feature_mask & (FOTUFILM_FRAME_NO_FILM | FOTUFILM_FRAME_DENSITY_IN | FOTUFILM_FRAME_LIGHT_OUT)) == 0) {
        const float count = configuration[FOTUFILM_CONFIG_DONOR_COUNT];
        if (!std::isfinite(count) || count < 0.0f || int32_t(count) > 1) return false;
    }
    if ((feature_mask & FOTUFILM_FRAME_FLARE) == 0) return true;
    if ((feature_mask & FOTUFILM_FRAME_FLARE_MEASURE) != 0) return true;
    for (int channel = 0; channel < 3; ++channel) {
        const float value = configuration[FOTUFILM_CONFIG_FLARE_MEAN + channel];
        if (!std::isfinite(value) || value < 0.0f) return false;
    }
    return true;
}

/// What a develop delivers of the frame it reads: the columns [x, x + columns) and rows
/// [y, y + rows), packed, `channels` floats a pixel (three for a light grid). Bounds inference
/// then takes each pixel outside the window only through the stages a delivered pixel reads it
/// from, and the delivered pixels are the same expressions over the same frame coordinates as a
/// whole frame's.
struct Window {
    int32_t x, columns, y, rows, channels;
};

FrameFunction frame_pipeline(Device device, int32_t feature_mask) {
#if FOTUFILM_HALIDE_HAS_CUDA
    if (device == kCuda)
        return fotufilm::aot::select_variant(kCudaVariants, std::size(kCudaVariants),
                                             feature_mask);
#endif
    return fotufilm::aot::select_variant(kVulkanVariants, std::size(kVulkanVariants),
                                         feature_mask);
}

/// A film's spectral tables as the host holds them.
struct Tables {
    const float *exposure, *film, *paper;
    int32_t dimension;
    uint64_t identifier;
};

/// Runs `attempt`, and once more when the device had no room for it. Vulkan's allocator keeps
/// blocks for every frame size it has seen, and the long-lived tables and tiles pin blocks among
/// them, so a large frame (an export beside the editor) can find no room: every device copy is
/// freed before the second try. Each device releases its own: the generic call also opens a Vulkan
/// instance on a CUDA run, which NVIDIA's driver crashes tearing down at exit.
template <typename Attempt>
int with_room(Device device, State &cache, const Attempt &attempt) {
    const int error = attempt();
    if (error != halide_error_code_device_malloc_failed
        && error != halide_error_code_out_of_memory) return error;
    cache.device_free();
    film_tile_store().device_free();
#if FOTUFILM_HALIDE_HAS_CUDA
    if (device == kCuda) {
        halide_cuda_release_unused_device_allocations(nullptr);
        fotufilm::LinuxCuda::shared().release_unused();
    } else
#endif
    halide_vulkan_release_unused_device_allocations(nullptr);
    return attempt();
}

/// One frame through its variant, `in` and `out` wherever they are. The caller holds the cache.
int run_frame(Device device, State &cache, FrameFunction pipeline, halide_buffer_t *in,
              halide_buffer_t *out, int32_t width, int32_t height, int32_t origin_x,
              int32_t origin_y, const float *configuration, const Tables &tables,
              int32_t feature_mask, uint32_t seed) {
    if (int error = cache.ensure(device, tables.exposure, tables.film, tables.paper,
                                 tables.dimension, tables.identifier)) return error;
    const fotufilm::ResolvedFrameParams frame(configuration, width, height, seed,
        (feature_mask & FOTUFILM_FRAME_REVERSAL) != 0, origin_x, origin_y);
    std::memcpy(cache.configuration.data(), configuration,
                FOTUFILM_FRAME_CONFIGURATION_COUNT * sizeof(float));
    cache.configuration.set_host_dirty();
    bool film_on = false;
    Buffer<float> film_tiles = film_tile_store().tiles_for(configuration, film_on);
    auto *cfg = cache.configuration.raw_buffer();
    auto *exposure = cache.exposure.raw_buffer();
    auto *film = cache.film.raw_buffer();
    auto *paper = cache.paper.raw_buffer();
    return pipeline(FOTUFILM_AOT_FRAME_ARGUMENTS(in, cfg, exposure, film, paper,
                                                 width, height, frame, seed, origin_x,
                                                 origin_y, feature_mask, configuration,
                                                 film_tiles.raw_buffer(), film_on ? 1 : 0),
                    out);
}

template <typename Element>
int32_t develop(const Element *input, Element *output, int32_t width, int32_t height,
                int32_t origin_x, int32_t origin_y, const float *configuration,
                const float *exposure_lut, const float *film_output_lut,
                const float *paper_output_lut, int32_t lut_dimension,
                uint64_t spectral_cache_id, int32_t feature_mask, uint32_t seed,
                Window window) {
    const Device device = chosen_device();
    if (device == kNone || !input || !output || !configuration || width <= 0 || height <= 0 ||
        window.x < 0 || window.columns <= 0 || window.x + window.columns > width ||
        window.y < 0 || window.rows <= 0 || window.y + window.rows > height ||
        !valid_flare_mean(configuration, feature_mask))
        return -1;
    const FrameFunction pipeline = frame_pipeline(device, feature_mask);
    if (!pipeline) return -3;
    State &cache = state();
    std::lock_guard<std::mutex> lock(cache.mutex);
    const Tables tables{exposure_lut, film_output_lut, paper_output_lut, lut_dimension,
                        spectral_cache_id};
    // The frame's buffers live only for one attempt, so a retry starts with none on the device.
    return with_room(device, cache, [&]() -> int {
        auto in = Buffer<Element>::make_interleaved(const_cast<Element *>(input), width, height, 4);
        auto out = Buffer<Element>::make_interleaved(output, window.columns, window.rows,
                                                     window.channels);
        if (window.x != 0) out.translate(0, window.x);
        if (window.y != 0) out.translate(1, window.y);
        in.set_host_dirty();
        const int error = run_frame(device, cache, pipeline, in.raw_buffer(), out.raw_buffer(),
                                    width, height, origin_x, origin_y, configuration, tables,
                                    feature_mask, seed);
        return error ? error : out.copy_to_host();
    });
}

}  // namespace

extern "C" int32_t fotufilm_halide_gpu_device(void) { return chosen_device(); }

extern "C" int32_t fotufilm_halide_cuda_available(void) { return chosen_device() != kNone; }

extern "C" int32_t fotufilm_halide_cuda_prepare(
    int32_t, const float *exposure_lut, const float *film_output_lut,
    const float *paper_output_lut, int32_t lut_dimension, uint64_t spectral_cache_id) {
    const Device device = chosen_device();
    if (device == kNone) return -1;
    State &cache = state();
    std::lock_guard<std::mutex> lock(cache.mutex);
    return cache.ensure(device, exposure_lut, film_output_lut, paper_output_lut, lut_dimension,
                        spectral_cache_id);
}

extern "C" int32_t fotufilm_halide_cuda_process_srgb8(
    const uint8_t *input, uint8_t *output, int32_t width, int32_t height,
    const float *configuration, const float *exposure_lut, const float *film_output_lut,
    const float *paper_output_lut, int32_t lut_dimension, uint64_t spectral_cache_id,
    int32_t feature_mask, uint32_t seed) {
    return develop(input, output, width, height, 0, 0, configuration, exposure_lut,
                   film_output_lut, paper_output_lut, lut_dimension, spectral_cache_id,
                   feature_mask & ~FOTUFILM_FRAME_FLOAT_IO, seed,
                   Window{0, width, 0, height, 4});
}

extern "C" int32_t fotufilm_halide_cuda_process_linear_float(
    const float *input, float *output, int32_t width, int32_t height,
    int32_t origin_x, int32_t origin_y, const float *configuration,
    const float *exposure_lut, const float *film_output_lut,
    const float *paper_output_lut, int32_t lut_dimension,
    uint64_t spectral_cache_id, int32_t feature_mask, uint32_t seed) {
    return develop(input, output, width, height, origin_x, origin_y, configuration,
                   exposure_lut, film_output_lut, paper_output_lut, lut_dimension,
                   spectral_cache_id, feature_mask | FOTUFILM_FRAME_FLOAT_IO, seed,
                   Window{0, width, 0, height, 4});
}

extern "C" int32_t fotufilm_halide_cuda_process_linear_float_tile(
    const float *input, float *output, int32_t width, int32_t height,
    int32_t out_x, int32_t out_columns, int32_t out_y, int32_t out_rows,
    int32_t origin_x, int32_t origin_y, const float *configuration,
    const float *exposure_lut, const float *film_output_lut,
    const float *paper_output_lut, int32_t lut_dimension,
    uint64_t spectral_cache_id, int32_t feature_mask, uint32_t seed) {
    return develop(input, output, width, height, origin_x, origin_y, configuration,
                   exposure_lut, film_output_lut, paper_output_lut, lut_dimension,
                   spectral_cache_id, feature_mask | FOTUFILM_FRAME_FLOAT_IO, seed,
                   Window{out_x, out_columns, out_y, out_rows, 4});
}

extern "C" int32_t fotufilm_halide_cuda_process_light_grid(
    const float *input, float *grid_out, int32_t width, int32_t height,
    int32_t out_x, int32_t out_columns, int32_t out_y, int32_t out_rows,
    int32_t origin_x, int32_t origin_y, const float *configuration,
    const float *exposure_lut, const float *film_output_lut,
    const float *paper_output_lut, int32_t lut_dimension,
    uint64_t spectral_cache_id, int32_t feature_mask, uint32_t seed) {
    // Unit stride only, a cell a pixel, as Layered Transport's heads leave it: a coarser grid's
    // cells would not fall on the window's pixels.
    if (!configuration
        || fotufilm_halation_stride(
               std::max(0, int32_t(configuration[FOTUFILM_CONFIG_HALATION_RADIUS]))) != 1)
        return -1;
    return develop(input, grid_out, width, height, origin_x, origin_y, configuration,
                   exposure_lut, film_output_lut, paper_output_lut, lut_dimension,
                   spectral_cache_id,
                   (feature_mask | FOTUFILM_FRAME_FLOAT_IO | FOTUFILM_FRAME_LIGHT_OUT)
                       & ~FOTUFILM_FRAME_FIELDS_IN,
                   seed, Window{out_x, out_columns, out_y, out_rows, 3});
}

// Device pointers stay a JIT feature: the desktop hands frames over in host memory.
extern "C" int32_t fotufilm_halide_cuda_process_device_srgb8(
    uint64_t, uint64_t, int32_t, int32_t, const float *, const float *, const float *,
    const float *, int32_t, uint64_t, int32_t, uint32_t) { return -1; }
extern "C" int32_t fotufilm_halide_cuda_process_device_linear_float(
    uint64_t, uint64_t, int32_t, int32_t, int32_t, int32_t, const float *, const float *,
    const float *, const float *, int32_t, uint64_t, int32_t, uint32_t) { return -1; }

extern "C" int32_t fotufilm_halide_metal_available(void) { return 0; }

#if FOTUFILM_HALIDE_HAS_CUDA
// The plug-in's frames (FotufilmGpuFrame.h).
struct fotufilm_gpu_frame {
    int64_t pixels = 0;
    bool pinned = false;
    float *scene_host = nullptr, *developed_host = nullptr;
    Buffer<float> scene, developed;
    int32_t width = 0, height = 0;
    /// Whether the scene was decoded on the device, where the host copy knows nothing of it.
    bool scene_on_device = false;

    /// Shapes the two pictures as a `new_width` by `new_height` frame.
    bool shape(int32_t new_width, int32_t new_height) {
        if (new_width <= 0 || new_height <= 0 || int64_t(new_width) * new_height > pixels)
            return false;
        if (new_width == width && new_height == height) return true;
        device_free();
        width = new_width;
        height = new_height;
        scene = Buffer<float>::make_interleaved(scene_host, width, height, 4);
        developed = Buffer<float>::make_interleaved(developed_host, width, height, 4);
        return true;
    }
    void device_free() {
        for (Buffer<float> *picture : {&scene, &developed}) {
            picture->set_device_dirty(false);
            picture->device_free();
        }
        scene_on_device = false;
    }
};

namespace {

/// A host's CUDA picture as a kernel's buffer, for one call.
class WrappedPicture {
public:
    WrappedPicture(const fotufilm_gpu_picture &picture, int32_t width, int32_t height)
        : picture_(picture.address, picture.stride, width, height) {
        if (!picture_) return;
        const halide_dimension_t shape[3] = {
            {0, width, 4}, {0, height, int32_t(picture_.row_step() * 4)}, {0, 4, 1}};
        buffer_ = Buffer<float>(static_cast<float *>(nullptr), 3, shape);
        wrapped_ = halide_cuda_wrap_device_ptr(nullptr, buffer_.raw_buffer(), picture_.top()) == 0;
    }
    ~WrappedPicture() {
        if (wrapped_) halide_cuda_detach_device_ptr(nullptr, buffer_.raw_buffer());
    }
    explicit operator bool() const { return wrapped_; }
    halide_buffer_t *read() {
        if (picture_.fetch() != 0) return nullptr;
        buffer_.set_device_dirty();
        return buffer_.raw_buffer();
    }
    halide_buffer_t *write() { return buffer_.raw_buffer(); }
    int finish() const { return picture_.finish(); }

private:
    fotufilm::HostPicture picture_;
    Buffer<float> buffer_;
    bool wrapped_ = false;
};

/// Waits for a picture's pixels to reach host memory: CUDA's copy into pinned memory is queued.
int arrive(Device device, Buffer<float> &picture) {
    const int error = picture.copy_to_host();
    if (error || device != kCuda || !fotufilm::LinuxCuda::shared().ready()) return error;
    return fotufilm::LinuxCuda::shared().synchronize();
}

}  // namespace

extern "C" fotufilm_gpu_frame *fotufilm_gpu_frame_create(int64_t pixels, int32_t pinned) {
    if (pixels <= 0) return nullptr;
    auto *frame = new fotufilm_gpu_frame;
    frame->pixels = pixels;
    const size_t bytes = size_t(pixels) * 4 * sizeof(float);
    if (pinned && chosen_device() == kCuda) {
        const auto &cuda = fotufilm::LinuxCuda::shared();
        frame->scene_host = static_cast<float *>(cuda.allocate_pinned(bytes));
        frame->developed_host = static_cast<float *>(cuda.allocate_pinned(bytes));
        frame->pinned = frame->scene_host && frame->developed_host;
        if (!frame->pinned) {
            if (frame->scene_host) cuda.free_pinned(frame->scene_host);
            if (frame->developed_host) cuda.free_pinned(frame->developed_host);
        }
    }
    if (!frame->pinned) {
        frame->scene_host = static_cast<float *>(std::malloc(bytes));
        frame->developed_host = static_cast<float *>(std::malloc(bytes));
    }
    if (!frame->scene_host || !frame->developed_host) {
        fotufilm_gpu_frame_destroy(frame);
        return nullptr;
    }
    return frame;
}

extern "C" void fotufilm_gpu_frame_destroy(fotufilm_gpu_frame *frame) {
    if (!frame) return;
    {
        State &cache = state();
        std::lock_guard<std::mutex> lock(cache.mutex);
        if (!cache.released) frame->device_free();
    }
    for (float *memory : {frame->scene_host, frame->developed_host}) {
        if (frame->pinned) fotufilm::LinuxCuda::shared().free_pinned(memory);
        else std::free(memory);
    }
    delete frame;
}

extern "C" float *fotufilm_gpu_frame_scene(fotufilm_gpu_frame *frame) {
    return frame->scene_host;
}
extern "C" float *fotufilm_gpu_frame_developed(fotufilm_gpu_frame *frame) {
    return frame->developed_host;
}
extern "C" void fotufilm_gpu_frame_reset(fotufilm_gpu_frame *frame) {
    frame->scene.set_device_dirty(false);
    frame->scene_on_device = false;
}

extern "C" int32_t fotufilm_gpu_frame_decode(
    fotufilm_gpu_frame *frame, const fotufilm_gpu_picture *source, int32_t width, int32_t height,
    const float *parameters, float *peak, int32_t *repaired) {
    const Device device = chosen_device();
    if (device == kNone || !frame || !parameters) return -1;
    State &cache = state();
    std::lock_guard<std::mutex> lock(cache.mutex);
    if (cache.released || !frame->shape(width, height)) return -1;
    const auto kernel = device == kCuda ? fotufilm_aot_cuda_decode : fotufilm_aot_vulkan_decode;
    const auto camera_kernel = device == kCuda ? fotufilm_aot_cuda_decode_camera
                                               : fotufilm_aot_vulkan_decode_camera;
    // A camera curve past the kernel's own transfers. What the report says is about the host's
    // numbers, not the curve, so it is read off them as they are.
    const bool camera = parameters[FOTUFILM_DECODE_TRANSFER] > 2.5f;
    Buffer<float> values(FOTUFILM_DECODE_PARAMETER_COUNT);
    std::copy_n(parameters, FOTUFILM_DECODE_PARAMETER_COUNT, values.data());
    const float transfer = values(FOTUFILM_DECODE_TRANSFER);
    // The report walks every pixel through the curves again: one row of it when nobody reads it.
    Buffer<float> report(2, peak ? height : 1);
    const int error = with_room(device, cache, [&]() -> int {
        std::optional<WrappedPicture> wrapped;
        halide_buffer_t *in = frame->developed.raw_buffer();
        if (source) {
            wrapped.emplace(*source, width, height);
            if (!*wrapped || !(in = wrapped->read())) return -1;
        } else {
            frame->developed.set_device_dirty(false);
            frame->developed.set_host_dirty();
        }
        frame->scene.set_host_dirty(false);
        int error = 0;
        if (!camera || peak) {
            values(FOTUFILM_DECODE_TRANSFER) = camera ? 0.0f : transfer;
            values.set_host_dirty();
            error = kernel(in, values.raw_buffer(), width, 0, height, frame->scene.raw_buffer(),
                           report.raw_buffer());
        }
        if (camera && !error) {
            values(FOTUFILM_DECODE_TRANSFER) = transfer;
            values.set_host_dirty();
            error = camera_kernel(in, values.raw_buffer(), frame->scene.raw_buffer());
        }
        return error;
    });
    if (error) return error;
    frame->scene_on_device = true;
    if (!peak) {
        report.set_device_dirty(false);
        return 0;
    }
    if (int unread = arrive(device, report)) return unread;
    *peak = 0;
    bool any = false;
    for (int32_t row = 0; row < height; ++row) {
        *peak = std::max(*peak, report(0, row));
        any |= report(1, row) != 0;
    }
    if (repaired) *repaired = any ? 1 : 0;
    return 0;
}

extern "C" int32_t fotufilm_gpu_frame_measure_tone(
    fotufilm_gpu_frame *frame, float *rows_out, int32_t grid_width, int32_t width, int32_t height,
    const float *configuration) {
    const Device device = chosen_device();
    if (device == kNone || !frame || !rows_out || grid_width <= 0 || !configuration) return -1;
    State &cache = state();
    std::lock_guard<std::mutex> lock(cache.mutex);
    if (cache.released || !frame->shape(width, height)) return -1;
    if (!frame->scene_on_device) frame->scene.set_host_dirty();
    // The tone reads no spectral table; the kernel's signature is the measurements'.
    static Buffer<float> &no_table = *new Buffer<float>(kLutValueCount);
    Buffer<float> values(const_cast<float *>(configuration), FOTUFILM_FRAME_CONFIGURATION_COUNT);
    Buffer<float> sums(rows_out, grid_width, height);
    const auto kernel = device == kCuda ? fotufilm_aot_cuda_measure_tone
                                        : fotufilm_aot_vulkan_measure_tone;
    const int error = with_room(device, cache, [&] {
        values.set_host_dirty();
        return kernel(frame->scene.raw_buffer(), values.raw_buffer(), no_table.raw_buffer(),
                      width, grid_width, 0, sums.raw_buffer());
    });
    return error ? error : arrive(device, sums);
}

extern "C" int32_t fotufilm_gpu_frame_read_scene(fotufilm_gpu_frame *frame, int32_t width,
                                                 int32_t height) {
    if (!frame) return -1;
    State &cache = state();
    std::lock_guard<std::mutex> lock(cache.mutex);
    if (cache.released || !frame->shape(width, height)) return -1;
    return frame->scene_on_device ? arrive(chosen_device(), frame->scene) : 0;
}

extern "C" int32_t fotufilm_gpu_frame_develop(
    fotufilm_gpu_frame *frame, const fotufilm_gpu_picture *source,
    const fotufilm_gpu_picture *output, int32_t width, int32_t height,
    const float *configuration, const float *exposure_lut, const float *film_output_lut,
    const float *paper_output_lut, int32_t lut_dimension, uint64_t spectral_cache_id,
    int32_t feature_mask, uint32_t seed) {
    const Device device = chosen_device();
    feature_mask |= FOTUFILM_FRAME_FLOAT_IO;
    if (device == kNone || !frame || !configuration
        || !valid_flare_mean(configuration, feature_mask)) return -1;
    const FrameFunction pipeline = frame_pipeline(device, feature_mask);
    if (!pipeline) return -3;
    State &cache = state();
    std::lock_guard<std::mutex> lock(cache.mutex);
    if (cache.released || !frame->shape(width, height)) return -1;
    const Tables tables{exposure_lut, film_output_lut, paper_output_lut, lut_dimension,
                        spectral_cache_id};
    return with_room(device, cache, [&]() -> int {
        std::optional<WrappedPicture> from, to;
        halide_buffer_t *in = frame->scene.raw_buffer();
        halide_buffer_t *out = frame->developed.raw_buffer();
        if (source) {
            from.emplace(*source, width, height);
            if (!*from || !(in = from->read())) return -1;
        } else if (!frame->scene_on_device) {
            frame->scene.set_host_dirty();
        }
        if (output) {
            to.emplace(*output, width, height);
            if (!*to) return -1;
            out = to->write();
        } else {
            frame->developed.set_host_dirty(false);
        }
        const int error = run_frame(device, cache, pipeline, in, out, width, height, 0, 0,
                                    configuration, tables, feature_mask, seed);
        if (error) return error;
        return output ? to->finish() : arrive(device, frame->developed);
    });
}

extern "C" int32_t fotufilm_gpu_takes_host_pictures(void) {
    return develops_on_cuda() && fotufilm::LinuxCuda::shared().ready();
}
extern "C" int32_t fotufilm_gpu_holds(uint64_t address) {
    return fotufilm_gpu_takes_host_pictures()
        && fotufilm::LinuxCuda::shared().context_of(address) != nullptr;
}
extern "C" void fotufilm_gpu_host_begin(void *stream) {
    const auto &cuda = fotufilm::LinuxCuda::shared();
    if (stream && cuda.ready()) cuda.order(stream, cuda.stream());
}
extern "C" void fotufilm_gpu_host_end(void *stream) {
    const auto &cuda = fotufilm::LinuxCuda::shared();
    if (!cuda.ready()) return;
    if (!stream || !cuda.order(cuda.stream(), stream)) cuda.synchronize();
}
extern "C" int32_t fotufilm_gpu_host_read(uint64_t from, float *to, int64_t pixels) {
    return fotufilm::LinuxCuda::shared().read(from, to, size_t(pixels) * 4 * sizeof(float));
}
extern "C" int32_t fotufilm_gpu_host_write(const float *from, uint64_t to, int64_t pixels) {
    return fotufilm::LinuxCuda::shared().write(from, to, size_t(pixels) * 4 * sizeof(float));
}
#endif

// Scan inversion on the CPU; the caller falls back to it when the device path (1) refuses.
extern "C" int32_t fotufilm_negative_scan(const float *in, float *out, int32_t w, int32_t h,
                                          const float *p, int32_t backend) {
    if (!in || !out || !p || w < 1 || h < 1 || w > 40000 || h > 40000
        || int64_t(w) * h > 150000000 || backend != 0) return -1;
    for (int c = 0; c < 3; ++c)
        if (!std::isfinite(p[c]) || !std::isfinite(p[c + 3]) || p[c] < 0 || p[c + 3] < p[c])
            return -1;
    if (!std::isfinite(p[6]) || p[6] < 0.1f || p[6] > 2.0f || !std::isfinite(p[7])) return -1;
    Buffer<float> input(const_cast<float *>(in), w, h, 3), output(out, w, h, 3);
    Buffer<float> params(const_cast<float *>(p), 8);
    return fotufilm_aot_negative_cpu(input, params, output);
}

// A scanned negative's light-frame division and plain reading (ScanPreparePipeline), in place.
extern "C" int32_t fotufilm_scan_prepare(const float *in, float *out, int32_t w, int32_t h,
                                         const float *light, int32_t lw, int32_t lh,
                                         const float *p) {
    if (!in || !out || !p || w < 1 || h < 1 || w > 40000 || h > 40000
        || int64_t(w) * h > 150000000) return -1;
    for (int i = 0; i < FOTUFILM_SCAN_PREPARE_PARAMETERS; ++i) if (!std::isfinite(p[i])) return -1;
    const bool lit = p[0] > 0.5f;
    if (lit && (!light || lw < 1 || lh < 1 || lw > 4096 || lh > 4096)) return -1;
    static const float none[3] = {1, 1, 1};
    auto input = Buffer<float>::make_interleaved(const_cast<float *>(in), w, h, 4);
    auto output = Buffer<float>::make_interleaved(out, w, h, 4);
    auto cells = Buffer<float>::make_interleaved(const_cast<float *>(lit ? light : none),
                                                 lit ? lw : 1, lit ? lh : 1, 3);
    Buffer<float> params(const_cast<float *>(p), FOTUFILM_SCAN_PREPARE_PARAMETERS);
    return fotufilm_aot_scan_prepare_cpu(input, cells, params, output);
}

// A trichromatic scan's layer and merge (Pipeline/Trichromatic.h); the measuring is shared C++.
extern "C" int32_t fotufilm_trichromatic_layer(const float *rgba, int32_t w, int32_t h,
                                               const float colour[3], float *layer) {
    float weights[3];
    if (!rgba || !layer || !fotufilm::trichromatic::valid_size(w, h)
        || !fotufilm::trichromatic::layer_weights(colour, weights)) return -1;
    auto input = Buffer<float>::make_interleaved(const_cast<float *>(rgba), w, h, 4);
    Buffer<float> output(layer, w, h), params(weights, 3);
    return fotufilm_aot_trichromatic_layer_cpu(input, params, output);
}

extern "C" int32_t fotufilm_trichromatic_merge(const float *red, const float *green,
                                               const float *blue, int32_t w, int32_t h,
                                               const float green_affine[6],
                                               const float blue_affine[6], uint8_t *file,
                                               int64_t size) {
    float p[15];
    if (!fotufilm::trichromatic::merge_header(red, green, blue, w, h, green_affine, blue_affine,
                                               file, size, p)) return -1;
    Buffer<float> r(const_cast<float *>(red), w, h), g(const_cast<float *>(green), w, h),
        b(const_cast<float *>(blue), w, h), params(p, 15);
    auto output = Buffer<uint16_t>::make_interleaved(
        reinterpret_cast<uint16_t *>(file + fotufilm::trichromatic::pixel_offset(h)), w, h, 3);
    return fotufilm_aot_trichromatic_merge_cpu(r, g, b, params, output);
}

// Layered Transport's spreading on the CPU; the desktop has no Metal (1).
extern "C" int32_t fotufilm_transport_available(int32_t backend) { return backend == 0; }

extern "C" int32_t fotufilm_transport_component(
    const float *exposure, float *accumulated, int32_t width, int32_t height, int32_t channels,
    const float *stencils, int32_t backend) {
    if (int32_t status = fotufilm_transport_validate(exposure, accumulated, width, height, channels,
                                                     stencils, backend)) return status;
    if (backend != 0) return -3;
    int32_t r[FOTUFILM_TRANSPORT_LEVELS];
    for (int l = 0; l < FOTUFILM_TRANSPORT_LEVELS; ++l) r[l] = int32_t(stencils[l]);
    Buffer<float> input(const_cast<float *>(exposure), width, height, channels);
    Buffer<float> sum(accumulated, width, height, channels);
    Buffer<float> table(const_cast<float *>(stencils), FOTUFILM_TRANSPORT_TABLE_FLOATS);
    Buffer<float> output(width, height, channels);
    int status = fotufilm_aot_transport_cpu(input, sum, table, r[0], r[1], r[2], r[3], r[4], r[5],
                                            r[6], r[7], r[8], r[9], r[10], r[11], r[12], output);
    if (!status) std::copy_n(output.data(), int64_t(width) * height * channels, accumulated);
    return status;
}

extern "C" fotufilm_transport_frame *fotufilm_transport_frame_begin(
    const float *scene, const float *configuration, float *sum, int32_t width, int32_t height,
    int32_t channels, int32_t backend) {
    if (backend != 0) return nullptr;
    return fotufilm::transport_frame::begin(fotufilm_aot_transport_domain_cpu,
                                            fotufilm_aot_transport_scene_cpu, nullptr, scene,
                                            configuration, sum, width, height, channels);
}

extern "C" int32_t fotufilm_transport_frame_add(fotufilm_transport_frame *frame,
                                                const float *configuration,
                                                const float *exposure_lut, const float *stencils) {
    return fotufilm::transport_frame::add(frame, configuration, exposure_lut, stencils);
}

extern "C" int32_t fotufilm_transport_frame_finish(fotufilm_transport_frame *frame, int32_t deliver) {
    return fotufilm::transport_frame::finish(frame, deliver);
}
extern "C" int32_t fotufilm_transport_metal_buffers_available(void) { return 0; }
extern "C" fotufilm_transport_frame *fotufilm_transport_frame_begin_metal(
    uint64_t, const float *, uint64_t, int32_t, int32_t, int32_t) { return nullptr; }

extern "C" int32_t fotufilm_halide_available(void) { return 0; }
// The Film tile builder needs the Halide compiler; the engine builds tiles in Swift instead.
extern "C" int32_t fotufilm_film_tile_build(int32_t, int32_t, int32_t, const float *, int32_t,
    const float *, const float *, int32_t, uint32_t, int32_t, float *) {
    return -3;
}
extern "C" int32_t fotufilm_halide_set_film_tiles(int32_t id, const float *tiles,
                                                  int64_t count) {
    return film_tile_store().set(id, tiles, count) ? 0 : -1;
}
extern "C" int32_t fotufilm_halide_set_extra_donor_lut(int32_t, const float *lut,
                                                       int64_t count) {
    if (!lut || count == 0) return 0;
    return count == int64_t(kLutValueCount) ? -2 : -1;
}
extern "C" int32_t fotufilm_halide_develop(
    const float *, const float *, const float *, float *, float *, float *,
    int32_t, int32_t, const float *, const float *, int32_t, int32_t,
    uint32_t) { return -1; }
extern "C" int32_t fotufilm_halide_print(
    const float *, const float *, const float *, float *, float *, float *,
    int32_t, int32_t, const float *, const float *, const float *, int32_t,
    int32_t) { return -1; }
extern "C" int32_t fotufilm_halide_process(
    const float *, const float *, const float *, float *, float *, float *,
    int32_t, int32_t, const float *, const float *, const float *,
    const float *, int32_t, int32_t, uint32_t) { return -1; }
extern "C" int32_t fotufilm_halide_process_strip(
    const float *, const float *, const float *, float *, float *, float *,
    int32_t, int32_t, int32_t, int32_t, int32_t, int32_t, int32_t, int32_t,
    const float *, const float *, const float *, const float *, int32_t,
    int32_t, uint32_t) { return -1; }
extern "C" int32_t fotufilm_halide_process_tile(
    const float *, const float *, const float *, float *, float *, float *,
    int32_t, int32_t, int32_t, int32_t, int32_t, int32_t, int32_t, int32_t,
    int32_t, int32_t, const float *, const float *, const float *, const float *,
    int32_t, int32_t, uint32_t) { return -1; }
extern "C" int32_t fotufilm_halide_process_tile_with_exposure(
    const float *, const float *, const float *, float *, float *, float *,
    int32_t, int32_t, int32_t, int32_t, int32_t, int32_t, int32_t, int32_t,
    int32_t, int32_t, const float *, const float *, const float *, const float *,
    int32_t, int32_t, uint32_t, const float *) { return -1; }
extern "C" int32_t fotufilm_halide_gaussian(
    const float *, float *, int32_t, int32_t, float, int32_t) { return -1; }
extern "C" int32_t fotufilm_halide_approximate_gaussian(
    const float *, float *, int32_t, int32_t, int32_t) { return -1; }

#endif
