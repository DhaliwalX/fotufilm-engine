// The CUDA driver beside Halide's runtime, for FotufilmHalideLinux.cpp: the context and stream the
// kernels run on, and a host's own pictures in CUDA memory.
//
// The kernels run in the device's primary context, the one a host that renders through the CUDA
// runtime allocates its pictures in, so they read and write those pictures in place. They run on
// one stream of the engine's own, ordered against the host's with events: Halide keeps idle
// allocations per stream, and a stream a host makes for each render would keep a set for each.
//
// The device memory they use is pooled here. Halide's own pool keeps 32 idle blocks, a frame needs
// more than that, and each one past them costs the frame a free that waits for the device.
#pragma once

#include <HalideRuntimeCuda.h>

#include <dlfcn.h>

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <mutex>
#include <type_traits>
#include <unordered_map>
#include <vector>

namespace fotufilm {

class LinuxCuda {
public:
    using Context = void *;
    using Stream = void *;
    using Event = void *;
    using Pointer = unsigned long long;

    /// Never destroyed: a frame on another thread may still use it while the process exits.
    static LinuxCuda &shared() {
        static LinuxCuda &cuda = *new LinuxCuda;
        return cuda;
    }

    /// Whether a device answered and Halide's kernels were moved onto its primary context.
    bool ready() const { return stream_ != nullptr; }

    /// Makes the engine's context current for a scope.
    class Scope {
    public:
        explicit Scope(Context context) { shared().ctx_push(context); }
        Scope() : Scope(shared().context_) {}
        ~Scope() { Context popped; shared().ctx_pop(&popped); }
        Scope(const Scope &) = delete;
        Scope &operator=(const Scope &) = delete;
    };

    /// The context a device pointer was allocated in, or null for anything else.
    Context context_of(Pointer pointer) const {
        unsigned int kind = 0;
        Context context = nullptr;
        constexpr int kContext = 1, kMemoryType = 2;
        constexpr unsigned int kDevice = 2;
        if (!ready() || pointer_attribute(&kind, kMemoryType, pointer) != 0 || kind != kDevice
            || pointer_attribute(&context, kContext, pointer) != 0) return nullptr;
        return context;
    }

    /// What is queued on `later` from here on waits for what `earlier` has queued so far.
    bool order(Stream earlier, Stream later) const {
        Context context = nullptr;
        if (stream_context(earlier, &context) != 0) return false;
        Scope scope(context);
        Event event = nullptr;
        if (event_create(&event, 2 /* CU_EVENT_DISABLE_TIMING */) != 0) return false;
        const bool ordered = event_record(event, earlier) == 0
            && stream_wait(later, event, 0) == 0;
        event_destroy(event);  // Released once it has completed.
        return ordered;
    }

    int synchronize() const {
        Scope scope;
        return stream_synchronize(stream_);
    }

    /// A copy from one device picture to another, in either's context, queued with the engine's
    /// work when both are in the engine's own and waited for otherwise.
    int copy(Pointer from, Pointer to, size_t bytes) const {
        const Context source = context_of(from), destination = context_of(to);
        if (!source || !destination) return -1;
        Scope scope;
        if (source == context_ && destination == context_)
            return copy_device(to, from, bytes, stream_);
        int error = stream_synchronize(stream_);
        if (!error) error = copy_peer(to, destination, from, source, bytes);
        return error;
    }

    int read(Pointer from, void *to, size_t bytes) const {
        const Context source = context_of(from);
        if (!source) return -1;
        if (synchronize() != 0) return -1;
        Scope scope(source);
        return copy_to_host(to, from, bytes);
    }

    int write(const void *from, Pointer to, size_t bytes) const {
        const Context destination = context_of(to);
        if (!destination) return -1;
        Scope scope(destination);
        return copy_from_host(to, from, bytes);
    }

    void *allocate_pinned(size_t bytes) const {
        void *memory = nullptr;
        if (!ready()) return nullptr;
        Scope scope;
        return host_allocate(&memory, bytes, 0) == 0 ? memory : nullptr;
    }
    void free_pinned(void *memory) const {
        Scope scope;
        host_free(memory);
    }

    /// Device memory from the pool: the idle block that fits best, or a new one. Everything that
    /// uses it is queued on the engine's one stream, so a block is free to take as soon as the
    /// work that used it last has been queued. Returns CUDA's status.
    int allocate(Pointer *pointer, size_t bytes) {
        std::lock_guard<std::mutex> lock(pool_mutex_);
        ++pool_clock_;
        auto best = idle_.end();
        for (auto block = idle_.begin(); block != idle_.end(); ++block) {
            if (block->bytes >= bytes && block->bytes - bytes <= bytes / 8
                && (best == idle_.end() || block->bytes < best->bytes)) best = block;
        }
        if (best != idle_.end()) {
            *pointer = best->pointer;
            sizes_[best->pointer] = best->bytes;
            idle_.erase(best);
            return 0;
        }
        // A size no frame has asked for in a while belongs to a timeline the host has left.
        release_idle(pool_clock_ > kIdleAllocations ? pool_clock_ - kIdleAllocations : 0);
        Scope scope;
        int error = device_allocate(pointer, bytes);
        if (error != 0 && !idle_.empty()) {
            release_idle(pool_clock_ + 1);
            error = device_allocate(pointer, bytes);
        }
        if (error == 0) sizes_[*pointer] = bytes;
        return error;
    }
    Pointer allocate(size_t bytes) {
        Pointer pointer = 0;
        return allocate(&pointer, bytes) == 0 ? pointer : 0;
    }
    int free(Pointer pointer) {
        std::lock_guard<std::mutex> lock(pool_mutex_);
        const auto held = sizes_.find(pointer);
        if (held == sizes_.end()) return device_free(pointer);
        idle_.push_back({pointer, held->second, pool_clock_});
        sizes_.erase(held);
        return 0;
    }
    /// Gives the pool's idle memory back to the device.
    void release_unused() {
        std::lock_guard<std::mutex> lock(pool_mutex_);
        release_idle(pool_clock_ + 1);
    }

    Context context() const { return context_; }
    Stream stream() const { return stream_; }

private:
    LinuxCuda() {
        void *driver = dlopen("libcuda.so.1", RTLD_NOW | RTLD_LOCAL);
        if (!driver) return;
        const auto bind = [&](auto &function, const char *name) {
            function = reinterpret_cast<std::remove_reference_t<decltype(function)>>(
                dlsym(driver, name));
            return function != nullptr;
        };
        int (*init)(unsigned int) = nullptr;
        int (*device_count)(int *) = nullptr;
        int (*device_get)(int *, int) = nullptr;
        int (*device_attribute)(int *, int, int) = nullptr;
        int (*primary_retain)(Context *, int) = nullptr;
        int (*stream_create)(Stream *, unsigned int) = nullptr;
        if (!bind(init, "cuInit") || !bind(device_count, "cuDeviceGetCount")
            || !bind(device_get, "cuDeviceGet") || !bind(device_attribute, "cuDeviceGetAttribute")
            || !bind(primary_retain, "cuDevicePrimaryCtxRetain")
            || !bind(stream_create, "cuStreamCreate") || !bind(ctx_push, "cuCtxPushCurrent_v2")
            || !bind(ctx_pop, "cuCtxPopCurrent_v2")
            || !bind(pointer_attribute, "cuPointerGetAttribute")
            || !bind(stream_context, "cuStreamGetCtx") || !bind(event_create, "cuEventCreate")
            || !bind(event_destroy, "cuEventDestroy_v2") || !bind(event_record, "cuEventRecord")
            || !bind(stream_wait, "cuStreamWaitEvent")
            || !bind(stream_synchronize, "cuStreamSynchronize")
            || !bind(copy_device, "cuMemcpyDtoDAsync_v2") || !bind(copy_peer, "cuMemcpyPeer")
            || !bind(copy_to_host, "cuMemcpyDtoH_v2") || !bind(copy_from_host, "cuMemcpyHtoD_v2")
            || !bind(host_allocate, "cuMemHostAlloc") || !bind(host_free, "cuMemFreeHost")
            || !bind(device_allocate, "cuMemAlloc_v2") || !bind(device_free, "cuMemFree_v2"))
            return;
        int count = 0;
        if (init(0) != 0 || device_count(&count) != 0 || count <= 0) return;
        // The device Halide would take: HL_GPU_DEVICE's, or the one with the most cores.
        int chosen = halide_get_gpu_device(nullptr);
        if (chosen < 0) {
            for (int index = 0, best = -1; index < count; ++index) {
                int device = 0, cores = 0;
                constexpr int kMultiprocessors = 16;
                if (device_get(&device, index) == 0
                    && device_attribute(&cores, kMultiprocessors, device) == 0 && cores >= best) {
                    best = cores;
                    chosen = index;
                }
            }
        }
        int device = 0;
        Context context = nullptr;
        if (device_get(&device, std::max(chosen, 0)) != 0
            || primary_retain(&context, device) != 0) return;
        context_ = context;
        ctx_push(context);
        Stream stream = nullptr;
        if (stream_create(&stream, 0) != 0) stream = nullptr;
        Context popped;
        ctx_pop(&popped);
        if (!stream) return;
        stream_ = stream;
        driver_ = driver;
        // Halide looks its CUDA functions up through this: the driver's, whatever name its library
        // is installed under, and the pool's for device memory.
        halide_set_custom_get_library_symbol([](void *library, const char *name) -> void * {
            if (std::strncmp(name, "cu", 2) != 0)
                return halide_default_get_library_symbol(library, name);
            if (std::strcmp(name, "cuMemAlloc_v2") == 0)
                return reinterpret_cast<void *>(+[](Pointer *pointer, size_t bytes) {
                    return shared().allocate(pointer, bytes);
                });
            if (std::strcmp(name, "cuMemFree_v2") == 0)
                return reinterpret_cast<void *>(+[](Pointer pointer) {
                    return shared().free(pointer);
                });
            return dlsym(shared().driver_, name);
        });
        halide_set_cuda_acquire_context([](void *, void **context, bool) {
            *context = shared().context_;
            return 0;
        });
        halide_set_cuda_release_context([](void *) { return 0; });
        halide_set_cuda_get_stream([](void *, void *, void **stream) {
            *stream = shared().stream_;
            return 0;
        });
    }

    struct Block {
        Pointer pointer;
        size_t bytes;
        uint64_t freed;
    };
    /// Several frames' worth: a frame asks for some 60 blocks.
    static constexpr uint64_t kIdleAllocations = 512;

    /// Frees the idle blocks last used before `moment`. The caller holds the pool.
    void release_idle(uint64_t moment) {
        Scope scope;
        for (size_t index = idle_.size(); index-- > 0;) {
            if (idle_[index].freed >= moment) continue;
            device_free(idle_[index].pointer);
            idle_.erase(idle_.begin() + index);
        }
    }

    std::mutex pool_mutex_;
    std::vector<Block> idle_;
    std::unordered_map<Pointer, size_t> sizes_;
    uint64_t pool_clock_ = 0;

    void *driver_ = nullptr;
    Context context_ = nullptr;
    Stream stream_ = nullptr;
    int (*ctx_push)(Context) = nullptr;
    int (*ctx_pop)(Context *) = nullptr;
    int (*pointer_attribute)(void *, int, Pointer) = nullptr;
    int (*stream_context)(Stream, Context *) = nullptr;
    int (*event_create)(Event *, unsigned int) = nullptr;
    int (*event_destroy)(Event) = nullptr;
    int (*event_record)(Event, Stream) = nullptr;
    int (*stream_wait)(Stream, Event, unsigned int) = nullptr;
    int (*stream_synchronize)(Stream) = nullptr;
    int (*copy_device)(Pointer, Pointer, size_t, Stream) = nullptr;
    int (*copy_peer)(Pointer, Context, Pointer, Context, size_t) = nullptr;
    int (*copy_to_host)(void *, Pointer, size_t) = nullptr;
    int (*copy_from_host)(Pointer, const void *, size_t) = nullptr;
    int (*host_allocate)(void **, size_t, unsigned int) = nullptr;
    int (*host_free)(void *) = nullptr;
    int (*device_allocate)(Pointer *, size_t) = nullptr;
    int (*device_free)(Pointer) = nullptr;
};

/// A host's picture as the kernels see it: packed components, top row first, whatever its rows'
/// stride. One on another of the machine's devices, where the host renders its frames in turn,
/// is copied across: in when it is read, and back out by `finish` when it was written.
class HostPicture {
public:
    HostPicture(uint64_t address, int64_t stride, int32_t width, int32_t height)
        : address_(address), stride_(stride), width_(width), height_(height) {
        LinuxCuda &cuda = LinuxCuda::shared();
        const LinuxCuda::Context context = cuda.context_of(address);
        if (!context || stride < width || width <= 0 || height <= 0) return;
        if (context == cuda.context()) at_ = address;
        else at_ = bounce_ = cuda.allocate(bytes());
    }
    ~HostPicture() { if (bounce_) LinuxCuda::shared().free(bounce_); }
    HostPicture(const HostPicture &) = delete;
    HostPicture &operator=(const HostPicture &) = delete;

    explicit operator bool() const { return at_ != 0; }

    /// Brings the pixels across for a kernel to read, or to write part of.
    int fetch() const {
        return bounce_ ? LinuxCuda::shared().copy(address_, bounce_, bytes()) : 0;
    }
    /// Takes what the kernels wrote back to the host's device.
    int finish() const {
        if (!bounce_) return 0;
        for (int32_t row = 0; row < height_; ++row) {
            const uint64_t offset = uint64_t(row) * stride_ * kPixel;
            if (int error = LinuxCuda::shared().copy(bounce_ + offset, address_ + offset,
                                                     size_t(width_) * kPixel)) return error;
        }
        return 0;
    }
    uint64_t top() const { return at_ + uint64_t(height_ - 1) * stride_ * kPixel; }
    int64_t row_step() const { return -stride_; }

private:
    static constexpr size_t kPixel = 4 * sizeof(float);
    size_t bytes() const { return (size_t(height_ - 1) * stride_ + width_) * kPixel; }

    uint64_t address_;
    int64_t stride_;
    int32_t width_, height_;
    uint64_t at_ = 0, bounce_ = 0;
};

}  // namespace fotufilm
