#pragma once
// FilmCompute: Purely-Slang GPU Hardware Abstraction Layer (Metal / WebGPU / Vulkan).
// Zero CPU pixel-rendering backend; strict typed handles, zero-copy external texture interop,
// binary pipeline archives, GPU timestamps, and unified Slang buffer->texture->sampler binding order.

#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <span>
#include <string>
#include <string_view>

namespace film::compute {

enum class GpuBackendKind : uint8_t {
    Metal  = 0,
    Vulkan = 1,
    WebGPU = 2,
};

enum class PixelFormat : uint8_t {
    RGBA16Uint   = 0, // Canonical scaled color DevelopedFilm density ([-0.34, 4.76] D, zero_code=4369)
    R32Float     = 1, // Canonical MonoSilver DevelopedFilm density (core baseline WebGPU/Metal/Vulkan)
    RGBA16Float  = 2, // SceneLinear / OutputLinear HDR
    RGBA32Float  = 3, // ExposureField / Scientific mastering density & 33^3 / 3x97x97 spectral LUTs
    RGBA8Unorm   = 4, // Core baseline compute & fragment delivery
    BGRA8Unorm   = 5, // Fragment render-target delivery
    RGB10A2Unorm = 6, // Fragment render-target 10-bit delivery
    RGBA16Unorm  = 7, // 16-bit normalized linear/sRGB/P3 render-target delivery
    R8Unorm      = 8, // 8-bit single-plane camera luma (NV12)
    RG8Unorm     = 9, // 8-bit bi-planar camera chroma (NV12)
    R16Unorm     = 10, // 10/16-bit single-plane camera luma (x420)
    RG16Unorm    = 11, // 10/16-bit bi-planar camera chroma (x420)
    RGB9E5Float  = 12, // Shared-exponent linear light at half RGBA16Float's bandwidth (Metal on Apple GPUs only)
    RGBA8Srgb    = 13, // Render target only: linear colour in, sRGB codes stored
};

constexpr uint32_t bytesPerPixel(PixelFormat fmt) noexcept {
    switch (fmt) {
        case PixelFormat::RGBA16Uint:   return 8;
        case PixelFormat::R32Float:     return 4;
        case PixelFormat::RGBA16Float:  return 8;
        case PixelFormat::RGBA32Float:  return 16;
        case PixelFormat::RGBA8Unorm:   return 4;
        case PixelFormat::BGRA8Unorm:   return 4;
        case PixelFormat::RGB10A2Unorm: return 4;
        case PixelFormat::RGBA16Unorm:  return 8;
        case PixelFormat::R8Unorm:      return 1;
        case PixelFormat::RG8Unorm:     return 2;
        case PixelFormat::R16Unorm:     return 2;
        case PixelFormat::RG16Unorm:    return 4;
        case PixelFormat::RGB9E5Float:  return 4;
        case PixelFormat::RGBA8Srgb:    return 4;
    }
    return 0;
}

enum class TextureDim : uint8_t {
    Tex2D = 0,
    Tex3D = 1,
};

enum class TextureUsage : uint32_t {
    None         = 0,
    Sampled      = 1u << 0,
    Storage      = 1u << 1,
    RenderTarget = 1u << 2,
    CopySrc      = 1u << 3,
    CopyDst      = 1u << 4,
    HostVisible  = 1u << 5, // Shared UMA storage where supported (zero-blit replaceRegion/getBytes)
};

constexpr TextureUsage operator|(TextureUsage a, TextureUsage b) noexcept {
    return static_cast<TextureUsage>(static_cast<uint32_t>(a) | static_cast<uint32_t>(b));
}
constexpr bool hasUsage(TextureUsage mask, TextureUsage flag) noexcept {
    return (static_cast<uint32_t>(mask) & static_cast<uint32_t>(flag)) != 0u;
}

enum class BufferUsage : uint32_t {
    None    = 0,
    Uniform = 1u << 0,
    Storage = 1u << 1,
    CopySrc = 1u << 2,
    CopyDst = 1u << 3,
};

constexpr BufferUsage operator|(BufferUsage a, BufferUsage b) noexcept {
    return static_cast<BufferUsage>(static_cast<uint32_t>(a) | static_cast<uint32_t>(b));
}
constexpr bool hasUsage(BufferUsage mask, BufferUsage flag) noexcept {
    return (static_cast<uint32_t>(mask) & static_cast<uint32_t>(flag)) != 0u;
}

struct TextureDesc {
    uint32_t     width       = 1;
    uint32_t     height      = 1;
    uint32_t     depth       = 1;
    PixelFormat  format      = PixelFormat::RGBA16Float;
    TextureDim   dim         = TextureDim::Tex2D;
    TextureUsage usage       = TextureUsage::Sampled | TextureUsage::Storage;
    const char*  debug_label = nullptr;

    uint64_t byteSize() const noexcept {
        return static_cast<uint64_t>(width) * height * depth * bytesPerPixel(format);
    }
};

struct BufferDesc {
    uint64_t    size_bytes  = 0;
    BufferUsage usage       = BufferUsage::Storage;
    const char* debug_label = nullptr;
};

struct SamplerDesc {
    bool linear_filter = true;
    bool clamp_to_edge = true;
};

struct GpuTextureHandle {
    uint64_t id = 0;
    constexpr bool valid() const noexcept { return id != 0; }
    constexpr bool operator==(const GpuTextureHandle& o) const noexcept = default;
};

struct GpuBufferHandle {
    uint64_t id = 0;
    constexpr bool valid() const noexcept { return id != 0; }
    constexpr bool operator==(const GpuBufferHandle& o) const noexcept = default;
};

struct GpuComputePipelineHandle {
    uint64_t id = 0;
    constexpr bool valid() const noexcept { return id != 0; }
};

struct GpuRenderPipelineHandle {
    uint64_t id = 0;
    constexpr bool valid() const noexcept { return id != 0; }
};

struct GpuSamplerHandle {
    uint64_t id = 0;
    constexpr bool valid() const noexcept { return id != 0; }
};

struct BufferBinding {
    GpuBufferHandle buffer{};
    uint64_t        offset      = 0;
    const void*     inline_data = nullptr; // Optional inline constant bytes (<= 4096 B); bypasses GPU buffer alloc
    uint32_t        inline_size = 0;

    static constexpr BufferBinding inlineBytes(const void* data, uint32_t size) noexcept {
        return BufferBinding{{}, 0, data, size};
    }
};

struct TextureBinding {
    GpuTextureHandle texture;
};

struct SamplerBinding {
    GpuSamplerHandle sampler;
};

// Canonical Slang binding convention (verified at shader compile time across MSL, WGSL, and SPIR-V):
//   buffers[0..B-1]  -> Metal [[buffer(i)]],  WGSL/Vulkan @binding(i)
//   textures[0..T-1] -> Metal [[texture(j)]], WGSL/Vulkan @binding(B + j)
//   samplers[0..S-1] -> Metal [[sampler(k)]], WGSL/Vulkan @binding(B + T + k)
struct BindGroup {
    std::span<const BufferBinding>  buffers{};
    std::span<const TextureBinding> textures{};
    std::span<const SamplerBinding> samplers{};
};

struct DispatchStats {
    double gpu_ms       = 0.0;
    double cpu_submit_ms = 0.0;
};

class IGpuCommandEncoder {
public:
    virtual ~IGpuCommandEncoder() = default;

    virtual void dispatchCompute(GpuComputePipelineHandle pipeline,
                                 const BindGroup& bindings,
                                 uint32_t grid_w,
                                 uint32_t grid_h,
                                 uint32_t grid_d = 1,
                                 uint32_t tg_w = 16,
                                 uint32_t tg_h = 16,
                                 uint32_t tg_d = 1) = 0;

    virtual void drawFullscreenFragment(GpuRenderPipelineHandle pipeline,
                                        GpuTextureHandle color_target,
                                        const BindGroup& bindings) = 0;

    virtual void drawSubrectFragment(GpuRenderPipelineHandle pipeline,
                                     GpuTextureHandle color_target,
                                     uint32_t dst_x,
                                     uint32_t dst_y,
                                     uint32_t dst_w,
                                     uint32_t dst_h,
                                     const BindGroup& bindings) {
        (void)dst_x; (void)dst_y; (void)dst_w; (void)dst_h;
        drawFullscreenFragment(pipeline, color_target, bindings);
    }

    virtual void copyTexture2DRegion(GpuTextureHandle src_tex,
                                     uint32_t src_x,
                                     uint32_t src_y,
                                     GpuTextureHandle dst_tex,
                                     uint32_t dst_x,
                                     uint32_t dst_y,
                                     uint32_t width,
                                     uint32_t height) {
        (void)src_tex; (void)src_x; (void)src_y; (void)dst_tex; (void)dst_x; (void)dst_y; (void)width; (void)height;
    }

    virtual void copyBufferToTexture2D(GpuBufferHandle src_buffer,
                                       uint64_t src_offset,
                                       uint32_t bytes_per_row,
                                       GpuTextureHandle dst_tex,
                                       uint32_t width,
                                       uint32_t height) = 0;

    virtual void copyBufferToTexture3D(GpuBufferHandle src_buffer,
                                       uint64_t src_offset,
                                       uint32_t bytes_per_row,
                                       uint32_t bytes_per_image,
                                       GpuTextureHandle dst_tex,
                                       uint32_t width,
                                       uint32_t height,
                                       uint32_t depth) = 0;

    virtual void clearBuffer(GpuBufferHandle buffer, uint64_t offset, uint64_t size_bytes) = 0;

    // Optional native OFX Metal-buffer ingest/egress encoded directly on the active command buffer.
    // transfer_mode: 0=Linear, 1=Gamma2.4, 2=sRGB, 3=DaVinciIntermediate, 4=ACEScct
    // mat3x3: optional 3x3 row-major matrix applied after EOTF (ingest) or before OETF (egress); nullptr => identity.
    // flags: bit 0 = premultiplied alpha, bit 1 = fit out-of-gamut colors on egress.
    virtual bool ofxMetalBufferToTexture(void* src_mtl_buffer, uint32_t row_stride_bytes, bool flip_y,
                                         uint32_t transfer_mode, const float* mat3x3,
                                         GpuTextureHandle dst_tex, uint32_t flags = 0u) {
        (void)src_mtl_buffer; (void)row_stride_bytes; (void)flip_y; (void)transfer_mode; (void)mat3x3; (void)dst_tex; (void)flags;
        return false;
    }
    virtual bool ofxTextureToMetalBuffer(GpuTextureHandle src_tex, void* dst_mtl_buffer,
                                         uint32_t row_stride_bytes, bool flip_y,
                                         uint32_t transfer_mode, const float* mat3x3,
                                         GpuTextureHandle alpha_src_tex = {}, uint32_t flags = 0u) {
        (void)src_tex; (void)dst_mtl_buffer; (void)row_stride_bytes; (void)flip_y; (void)transfer_mode; (void)mat3x3; (void)alpha_src_tex; (void)flags;
        return false;
    }
};

class IGpuDevice {
public:
    virtual ~IGpuDevice() = default;

    virtual GpuBackendKind backendKind() const noexcept = 0;
    virtual std::string    deviceName() const = 0;
    /// Whether a fullscreen pass can draw into `format` here. Phones and browsers often lack RGBA16Unorm.
    virtual bool           canRenderTo(PixelFormat format) const noexcept { (void)format; return true; }

    virtual GpuTextureHandle createTexture(const TextureDesc& desc) = 0;
    virtual void             destroyTexture(GpuTextureHandle handle) = 0;
    virtual TextureDesc      textureDesc(GpuTextureHandle handle) const noexcept = 0;

    // Zero-copy native GPU texture wrap (MTLTexture* on Metal, WGPUTexture on WebGPU, VkImage on Vulkan).
    // Caller retains ownership; destroyTexture() unregisters the handle without freeing the native resource.
    virtual GpuTextureHandle wrapExternalTexture(void* native_handle, const TextureDesc& desc) = 0;

    virtual GpuBufferHandle createBuffer(const BufferDesc& desc) = 0;
    virtual void            destroyBuffer(GpuBufferHandle handle) = 0;
    virtual bool            uploadBuffer(GpuBufferHandle handle, std::span<const uint8_t> data, uint64_t offset = 0) = 0;
    virtual bool            readbackBuffer(GpuBufferHandle handle, std::span<uint8_t> dst, uint64_t offset = 0) = 0;

    virtual bool uploadTexture2D(GpuTextureHandle handle, std::span<const uint8_t> data, uint32_t bytes_per_row = 0) = 0;
    virtual bool readbackTexture2D(GpuTextureHandle handle, std::span<uint8_t> dst, uint32_t bytes_per_row = 0) = 0;

    virtual GpuSamplerHandle createSampler(const SamplerDesc& desc) = 0;
    virtual void             destroySampler(GpuSamplerHandle handle) = 0;

    // Binary pipeline archive persistence (MTLBinaryArchive on Metal, VkPipelineCache on Vulkan)
    virtual bool loadBinaryArchive(const std::string& path) = 0;
    virtual bool saveBinaryArchive(const std::string& path) = 0;

    virtual GpuComputePipelineHandle createComputePipeline(std::string_view shader_stem,
                                                           std::string_view entry_name,
                                                           bool fail_on_archive_miss = false) = 0;

    virtual GpuRenderPipelineHandle createFullscreenRenderPipeline(std::string_view vs_shader_stem,
                                                                   std::string_view vs_entry_name,
                                                                   std::string_view fs_shader_stem,
                                                                   std::string_view fs_entry_name,
                                                                   PixelFormat target_format,
                                                                   bool fail_on_archive_miss = false) = 0;

    // Pipelines created between the two compile side by side where the backend can. A missing shader
    // still answers with no handle at once; the others may not be used until endPipelineBatch, which
    // waits for every compile and says whether they all succeeded.
    virtual void beginPipelineBatch() {}
    virtual bool endPipelineBatch() { return true; }

    virtual bool submitAndWait(const std::function<void(IGpuCommandEncoder&)>& record,
                               DispatchStats* out_stats = nullptr) = 0;

    virtual bool submitOnQueue(void* external_queue,
                               bool wait_for_completion,
                               const std::function<void(IGpuCommandEncoder&)>& record,
                               DispatchStats* out_stats = nullptr) {
        (void)external_queue;
        (void)wait_for_completion;
        return submitAndWait(record, out_stats);
    }

    // Encode commands directly into a caller-owned, not-yet-committed native command buffer
    // (id<MTLCommandBuffer> on Metal) without committing or waiting.
    virtual bool encodeIntoExternalCommandBuffer(void* external_cmd_buf,
                                                 const std::function<void(IGpuCommandEncoder&)>& record) {
        (void)external_cmd_buf;
        (void)record;
        return false;
    }

    virtual void trimScratch() {}

    virtual uint64_t allocatedTextureBytes() const noexcept = 0;
    virtual uint64_t allocatedBufferBytes() const noexcept { return 0; }
    virtual uint64_t peakTextureBytes() const noexcept = 0;
    virtual void     resetPeakTextureBytes() noexcept = 0;

    virtual std::string lastError() const { return {}; }
    virtual void        clearLastError() {}
};

#if defined(__APPLE__)
std::unique_ptr<IGpuDevice> createMetalDevice(const std::string& compiled_shader_dir,
                                              void* external_mtl_device = nullptr,
                                              void* external_mtl_queue = nullptr);
#endif
#if defined(__EMSCRIPTEN__)
std::unique_ptr<IGpuDevice> createWebGpuDevice(const std::string& compiled_shader_dir);
#endif
#if defined(FILM_ENABLE_VULKAN)
/// Null when no GPU here can run Vogel; `out_error` then says why.
std::unique_ptr<IGpuDevice> createVulkanDevice(const std::string& compiled_shader_dir,
                                               std::string* out_error = nullptr);
#endif

} // namespace film::compute
