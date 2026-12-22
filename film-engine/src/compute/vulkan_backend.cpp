// FilmCompute Vulkan backend (Linux, Android, Windows; macOS through MoltenVK for parity tests).
//
// Implements the film::compute::IGpuDevice + IGpuCommandEncoder contract on core Vulkan 1.1 with no
// optional device feature. The driver is loaded at run time, so a machine without one still loads the
// library and hears "no device" instead of failing to link.
//
// How it differs from the Metal backend, which behaves the same from outside:
//   - Metal tracks hazards itself. Here the encoder keeps the resources touched since the last
//     barrier and places one only where a pass reads or overwrites what an earlier pass wrote.
//   - Metal command buffers retain what they use. Here a submission holds shared references until its
//     fence signals, so a texture destroyed while the GPU still reads it is freed afterwards.
//   - Metal's setBytes takes a snapshot of small constants. Here each submission has an arena for them.
//   - Images stay in VK_IMAGE_LAYOUT_GENERAL, and start out cleared to zero as they do on WebGPU.

#if defined(FILM_ENABLE_VULKAN)

#include "film/compute/backend.hpp"

#define VK_NO_PROTOTYPES
#include <vulkan/vulkan.h>

#if defined(_WIN32)
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#else
#include <dlfcn.h>
#endif

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <fstream>
#include <iostream>
#include <mutex>
#include <thread>
#include <unordered_map>
#include <utility>
#include <vector>

namespace film::compute {

namespace {

// ── Function table ──────────────────────────────────────────────────────────────────────────────

#define FILM_VK_GLOBAL_FUNCTIONS(X) \
    X(vkCreateInstance)             \
    X(vkEnumerateInstanceExtensionProperties) \
    X(vkEnumerateInstanceLayerProperties)

#define FILM_VK_INSTANCE_FUNCTIONS(X)        \
    X(vkDestroyInstance)                     \
    X(vkEnumeratePhysicalDevices)            \
    X(vkGetPhysicalDeviceProperties)         \
    X(vkGetPhysicalDeviceMemoryProperties)   \
    X(vkGetPhysicalDeviceQueueFamilyProperties) \
    X(vkGetPhysicalDeviceFormatProperties)   \
    X(vkGetPhysicalDeviceFeatures2)          \
    X(vkEnumerateDeviceExtensionProperties)  \
    X(vkCreateDevice)                        \
    X(vkGetDeviceProcAddr)

#define FILM_VK_DEVICE_FUNCTIONS(X) \
    X(vkDestroyDevice)              \
    X(vkDeviceWaitIdle)             \
    X(vkGetDeviceQueue)             \
    X(vkQueueSubmit)                \
    X(vkCreateImage)                \
    X(vkDestroyImage)               \
    X(vkGetImageMemoryRequirements) \
    X(vkBindImageMemory)            \
    X(vkCreateImageView)            \
    X(vkDestroyImageView)           \
    X(vkCreateBuffer)               \
    X(vkDestroyBuffer)              \
    X(vkGetBufferMemoryRequirements) \
    X(vkBindBufferMemory)           \
    X(vkAllocateMemory)             \
    X(vkFreeMemory)                 \
    X(vkMapMemory)                  \
    X(vkCreateSampler)              \
    X(vkDestroySampler)             \
    X(vkCreateShaderModule)         \
    X(vkDestroyShaderModule)        \
    X(vkCreateDescriptorSetLayout)  \
    X(vkDestroyDescriptorSetLayout) \
    X(vkCreatePipelineLayout)       \
    X(vkDestroyPipelineLayout)      \
    X(vkCreatePipelineCache)        \
    X(vkDestroyPipelineCache)       \
    X(vkGetPipelineCacheData)       \
    X(vkMergePipelineCaches)        \
    X(vkCreateComputePipelines)     \
    X(vkCreateGraphicsPipelines)    \
    X(vkDestroyPipeline)            \
    X(vkCreateRenderPass)           \
    X(vkDestroyRenderPass)          \
    X(vkCreateFramebuffer)          \
    X(vkDestroyFramebuffer)         \
    X(vkCreateDescriptorPool)       \
    X(vkDestroyDescriptorPool)      \
    X(vkResetDescriptorPool)        \
    X(vkAllocateDescriptorSets)     \
    X(vkUpdateDescriptorSets)       \
    X(vkCreateCommandPool)          \
    X(vkDestroyCommandPool)         \
    X(vkResetCommandPool)           \
    X(vkAllocateCommandBuffers)     \
    X(vkBeginCommandBuffer)         \
    X(vkEndCommandBuffer)           \
    X(vkCreateFence)                \
    X(vkDestroyFence)               \
    X(vkResetFences)                \
    X(vkWaitForFences)              \
    X(vkGetFenceStatus)             \
    X(vkCreateQueryPool)            \
    X(vkDestroyQueryPool)           \
    X(vkGetQueryPoolResults)        \
    X(vkCmdResetQueryPool)          \
    X(vkCmdWriteTimestamp)          \
    X(vkCmdPipelineBarrier)         \
    X(vkCmdBindPipeline)            \
    X(vkCmdBindDescriptorSets)      \
    X(vkCmdDispatch)                \
    X(vkCmdBeginRenderPass)         \
    X(vkCmdEndRenderPass)           \
    X(vkCmdSetViewport)             \
    X(vkCmdSetScissor)              \
    X(vkCmdDraw)                    \
    X(vkCmdCopyImage)               \
    X(vkCmdCopyBufferToImage)       \
    X(vkCmdCopyImageToBuffer)       \
    X(vkCmdFillBuffer)              \
    X(vkCmdClearColorImage)

struct VkApi {
    PFN_vkGetInstanceProcAddr vkGetInstanceProcAddr = nullptr;
#define FILM_VK_DECLARE(name) PFN_##name name = nullptr;
    FILM_VK_GLOBAL_FUNCTIONS(FILM_VK_DECLARE)
    FILM_VK_INSTANCE_FUNCTIONS(FILM_VK_DECLARE)
    FILM_VK_DEVICE_FUNCTIONS(FILM_VK_DECLARE)
#undef FILM_VK_DECLARE
};

/// The driver's entry point. The library is never unloaded: several drivers keep threads or exit
/// handlers that outlive the last device.
PFN_vkGetInstanceProcAddr loadVulkanLibrary() {
    static PFN_vkGetInstanceProcAddr entry = []() -> PFN_vkGetInstanceProcAddr {
        std::vector<std::string> names;
        if (const char* named = std::getenv("FILM_VULKAN_LIBRARY"); named && named[0]) names.emplace_back(named);
#if defined(_WIN32)
        names.emplace_back("vulkan-1.dll");
        for (const auto& name : names) {
            if (HMODULE lib = LoadLibraryA(name.c_str())) {
                if (auto fn = reinterpret_cast<PFN_vkGetInstanceProcAddr>(
                        reinterpret_cast<void*>(GetProcAddress(lib, "vkGetInstanceProcAddr")))) return fn;
            }
        }
#else
#if defined(__APPLE__)
        names.emplace_back("libvulkan.1.dylib");
        names.emplace_back("libMoltenVK.dylib");
#else
        names.emplace_back("libvulkan.so.1");
        names.emplace_back("libvulkan.so"); // Android's own name
#endif
        for (const auto& name : names) {
            if (void* lib = dlopen(name.c_str(), RTLD_NOW | RTLD_LOCAL)) {
                if (auto fn = reinterpret_cast<PFN_vkGetInstanceProcAddr>(dlsym(lib, "vkGetInstanceProcAddr"))) return fn;
            }
        }
#endif
        return nullptr;
    }();
    return entry;
}

// ── Formats ─────────────────────────────────────────────────────────────────────────────────────

VkFormat toVkFormat(PixelFormat fmt) noexcept {
    switch (fmt) {
        case PixelFormat::RGBA16Uint:   return VK_FORMAT_R16G16B16A16_UINT;
        case PixelFormat::R32Float:     return VK_FORMAT_R32_SFLOAT;
        case PixelFormat::RGBA16Float:  return VK_FORMAT_R16G16B16A16_SFLOAT;
        case PixelFormat::RGBA32Float:  return VK_FORMAT_R32G32B32A32_SFLOAT;
        case PixelFormat::RGBA8Unorm:   return VK_FORMAT_R8G8B8A8_UNORM;
        case PixelFormat::BGRA8Unorm:   return VK_FORMAT_B8G8R8A8_UNORM;
        case PixelFormat::RGB10A2Unorm: return VK_FORMAT_A2B10G10R10_UNORM_PACK32;
        case PixelFormat::RGBA16Unorm:  return VK_FORMAT_R16G16B16A16_UNORM;
        case PixelFormat::R8Unorm:      return VK_FORMAT_R8_UNORM;
        case PixelFormat::RG8Unorm:     return VK_FORMAT_R8G8_UNORM;
        case PixelFormat::R16Unorm:     return VK_FORMAT_R16_UNORM;
        case PixelFormat::RG16Unorm:    return VK_FORMAT_R16G16_UNORM;
        case PixelFormat::RGB9E5Float:  return VK_FORMAT_E5B9G9R9_UFLOAT_PACK32;
        case PixelFormat::RGBA8Srgb:    return VK_FORMAT_R8G8B8A8_SRGB;
    }
    return VK_FORMAT_UNDEFINED;
}

const char* formatName(PixelFormat fmt) noexcept {
    switch (fmt) {
        case PixelFormat::RGBA16Uint:   return "RGBA16Uint";
        case PixelFormat::R32Float:     return "R32Float";
        case PixelFormat::RGBA16Float:  return "RGBA16Float";
        case PixelFormat::RGBA32Float:  return "RGBA32Float";
        case PixelFormat::RGBA8Unorm:   return "RGBA8Unorm";
        case PixelFormat::BGRA8Unorm:   return "BGRA8Unorm";
        case PixelFormat::RGB10A2Unorm: return "RGB10A2Unorm";
        case PixelFormat::RGBA16Unorm:  return "RGBA16Unorm";
        case PixelFormat::R8Unorm:      return "R8Unorm";
        case PixelFormat::RG8Unorm:     return "RG8Unorm";
        case PixelFormat::R16Unorm:     return "R16Unorm";
        case PixelFormat::RG16Unorm:    return "RG16Unorm";
        case PixelFormat::RGB9E5Float:  return "RGB9E5Float";
        case PixelFormat::RGBA8Srgb:    return "RGBA8Srgb";
    }
    return "?";
}

// ── SPIR-V reflection: which descriptor each binding of a module needs ───────────────────────────

struct ShaderBinding {
    uint32_t         binding = 0;
    VkDescriptorType type    = VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER;
    bool             writes  = false;
};

bool isBufferType(VkDescriptorType t) noexcept {
    return t == VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER || t == VK_DESCRIPTOR_TYPE_STORAGE_BUFFER;
}

/// Reads set 0 of a module. Fails on anything the FilmCompute binding convention does not use.
bool reflectSpirv(const std::vector<uint32_t>& code, std::vector<ShaderBinding>& out, std::string& err) {
    constexpr uint32_t kMagic = 0x07230203u;
    if (code.size() < 5 || code[0] != kMagic) { err = "not a SPIR-V module"; return false; }

    enum : uint16_t {
        OpTypeImage = 25, OpTypeSampler = 26, OpTypeStruct = 30, OpTypePointer = 32,
        OpVariable = 59, OpDecorate = 71, OpMemberDecorate = 72,
    };
    enum : uint32_t {
        DecBlock = 2, DecBufferBlock = 3, DecNonWritable = 24, DecBinding = 33, DecDescriptorSet = 34,
        ClassUniformConstant = 0, ClassUniform = 2, ClassStorageBuffer = 12,
    };
    struct IdInfo {
        uint16_t op = 0;
        uint32_t sampled = 0;        // OpTypeImage: 1 = sampled, 2 = storage
        uint32_t members = 0;        // OpTypeStruct
        uint32_t readonly_members = 0;
        uint32_t pointee = 0, storage = 0; // OpTypePointer
        uint32_t type = 0;           // OpVariable
        uint32_t set = ~0u, binding = ~0u;
        bool     buffer_block = false, non_writable = false;
    };
    std::unordered_map<uint32_t, IdInfo> ids;
    std::vector<uint32_t> variables;

    for (size_t i = 5; i < code.size();) {
        const uint16_t op    = static_cast<uint16_t>(code[i] & 0xFFFFu);
        const uint32_t words = code[i] >> 16;
        if (words == 0 || i + words > code.size()) { err = "truncated SPIR-V module"; return false; }
        const uint32_t* w = &code[i];
        switch (op) {
            case OpTypeImage:
                if (words >= 9) { auto& t = ids[w[1]]; t.op = op; t.sampled = w[7]; }
                break;
            case OpTypeSampler: ids[w[1]].op = op; break;
            case OpTypeStruct: { auto& t = ids[w[1]]; t.op = op; t.members = words - 2; break; }
            case OpTypePointer: { auto& t = ids[w[1]]; t.op = op; t.storage = w[2]; t.pointee = w[3]; break; }
            case OpVariable: {
                auto& v = ids[w[2]]; v.op = op; v.type = w[1]; v.storage = w[3];
                variables.push_back(w[2]);
                break;
            }
            case OpDecorate: {
                auto& t = ids[w[1]];
                if (w[2] == DecDescriptorSet && words >= 4) t.set = w[3];
                else if (w[2] == DecBinding && words >= 4) t.binding = w[3];
                else if (w[2] == DecBufferBlock) t.buffer_block = true;
                else if (w[2] == DecNonWritable) t.non_writable = true;
                break;
            }
            case OpMemberDecorate:
                if (w[3] == DecNonWritable) ++ids[w[1]].readonly_members;
                break;
            default: break;
        }
        i += words;
    }

    for (uint32_t id : variables) {
        const IdInfo v = ids[id];
        if (v.binding == ~0u) continue; // stage input/output, workgroup memory
        if (v.set != 0u && v.set != ~0u) { err = "binding outside descriptor set 0"; return false; }
        const IdInfo ptr = ids[v.type];
        const IdInfo ty  = ids[ptr.pointee];
        ShaderBinding b;
        b.binding = v.binding;
        const bool readonly = v.non_writable || (ty.members > 0 && ty.readonly_members >= ty.members);
        if (v.storage == ClassStorageBuffer || (v.storage == ClassUniform && ty.buffer_block)) {
            b.type   = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER;
            b.writes = !readonly;
        } else if (v.storage == ClassUniform) {
            b.type = VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER;
        } else if (v.storage == ClassUniformConstant && ty.op == OpTypeSampler) {
            b.type = VK_DESCRIPTOR_TYPE_SAMPLER;
        } else if (v.storage == ClassUniformConstant && ty.op == OpTypeImage && ty.sampled == 2u) {
            b.type   = VK_DESCRIPTOR_TYPE_STORAGE_IMAGE;
            b.writes = !v.non_writable;
        } else if (v.storage == ClassUniformConstant && ty.op == OpTypeImage) {
            b.type = VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE;
        } else {
            err = "binding " + std::to_string(v.binding) + " has a descriptor type FilmCompute does not use";
            return false;
        }
        out.push_back(b);
    }
    std::sort(out.begin(), out.end(), [](const auto& a, const auto& b) { return a.binding < b.binding; });
    for (size_t i = 1; i < out.size(); ++i) {
        if (out[i].binding == out[i - 1].binding) { err = "two resources share binding " + std::to_string(out[i].binding); return false; }
    }
    return true;
}

// ── GPU objects, freed when the last reference (the handle or a running submission) goes ─────────

/// The function table and device every object needs to free itself.
struct DeviceCore {
    VkApi    vk{};
    VkDevice device = VK_NULL_HANDLE;
};

struct GpuObject {
    explicit GpuObject(DeviceCore& c) : core(c) {}
    virtual ~GpuObject() = default;
    GpuObject(const GpuObject&) = delete;
    GpuObject& operator=(const GpuObject&) = delete;
    DeviceCore& core;
};
using GpuObjectRef = std::shared_ptr<GpuObject>;

struct VulkanTexture final : GpuObject {
    using GpuObject::GpuObject;
    ~VulkanTexture() override {
        if (framebuffer) core.vk.vkDestroyFramebuffer(core.device, framebuffer, nullptr);
        if (view)        core.vk.vkDestroyImageView(core.device, view, nullptr);
        if (image)       core.vk.vkDestroyImage(core.device, image, nullptr);
        if (memory)      core.vk.vkFreeMemory(core.device, memory, nullptr);
    }
    VkImage        image       = VK_NULL_HANDLE;
    VkDeviceMemory memory      = VK_NULL_HANDLE;
    VkImageView    view        = VK_NULL_HANDLE;
    VkFramebuffer  framebuffer = VK_NULL_HANDLE; // render targets only
    TextureDesc    desc{};
};

struct VulkanBuffer final : GpuObject {
    using GpuObject::GpuObject;
    ~VulkanBuffer() override {
        if (buffer) core.vk.vkDestroyBuffer(core.device, buffer, nullptr);
        if (memory) core.vk.vkFreeMemory(core.device, memory, nullptr); // also unmaps
    }
    VkBuffer       buffer = VK_NULL_HANDLE;
    VkDeviceMemory memory = VK_NULL_HANDLE;
    uint8_t*       mapped = nullptr;
    BufferDesc     desc{};
};

struct VulkanSampler final : GpuObject {
    using GpuObject::GpuObject;
    ~VulkanSampler() override { if (sampler) core.vk.vkDestroySampler(core.device, sampler, nullptr); }
    VkSampler sampler = VK_NULL_HANDLE;
};

struct VulkanShader final : GpuObject {
    using GpuObject::GpuObject;
    ~VulkanShader() override { if (module) core.vk.vkDestroyShaderModule(core.device, module, nullptr); }
    VkShaderModule             module = VK_NULL_HANDLE;
    std::vector<ShaderBinding> bindings;
};

struct VulkanPipeline final : GpuObject {
    using GpuObject::GpuObject;
    ~VulkanPipeline() override {
        if (pipeline)   core.vk.vkDestroyPipeline(core.device, pipeline, nullptr);
        if (layout)     core.vk.vkDestroyPipelineLayout(core.device, layout, nullptr);
        if (set_layout) core.vk.vkDestroyDescriptorSetLayout(core.device, set_layout, nullptr);
    }
    VkPipeline                 pipeline   = VK_NULL_HANDLE;
    VkPipelineLayout           layout     = VK_NULL_HANDLE;
    VkDescriptorSetLayout      set_layout = VK_NULL_HANDLE;
    std::vector<ShaderBinding> bindings;
    std::string                name;
    PixelFormat                target_format = PixelFormat::RGBA8Unorm; // render pipelines only
};

constexpr VkDeviceSize kArenaChunkBytes  = 256u * 1024u;
constexpr uint32_t     kSetsPerPool      = 128u;
constexpr size_t       kMaxInFlight      = 16u;
constexpr uint64_t     kStagingChunkBytes = 64ull * 1024ull * 1024ull;

/// Everything one submission owns until its fence signals.
struct Submission {
    VkCommandPool                              pool      = VK_NULL_HANDLE;
    VkCommandBuffer                            init_cmd  = VK_NULL_HANDLE; // clears new images first
    VkCommandBuffer                            cmd       = VK_NULL_HANDLE;
    VkFence                                    fence     = VK_NULL_HANDLE;
    VkQueryPool                                timestamps = VK_NULL_HANDLE;
    std::vector<VkDescriptorPool>              set_pools;
    size_t                                     set_pool_index = 0;
    std::vector<std::shared_ptr<VulkanBuffer>> arena;
    size_t                                     arena_index  = 0;
    VkDeviceSize                               arena_offset = 0;
    std::vector<GpuObjectRef>                  refs;
};

class VulkanDevice;

class VulkanCommandEncoder final : public IGpuCommandEncoder {
public:
    VulkanCommandEncoder(VulkanDevice& dev, Submission& sub) : dev_(dev), sub_(sub) {}

    void dispatchCompute(GpuComputePipelineHandle pipeline, const BindGroup& bindings,
                         uint32_t grid_w, uint32_t grid_h, uint32_t grid_d,
                         uint32_t tg_w, uint32_t tg_h, uint32_t tg_d) override;
    void drawFullscreenFragment(GpuRenderPipelineHandle pipeline, GpuTextureHandle color_target,
                                const BindGroup& bindings) override;
    void drawSubrectFragment(GpuRenderPipelineHandle pipeline, GpuTextureHandle color_target,
                             uint32_t dst_x, uint32_t dst_y, uint32_t dst_w, uint32_t dst_h,
                             const BindGroup& bindings) override;
    void copyTexture2DRegion(GpuTextureHandle src_tex, uint32_t src_x, uint32_t src_y,
                             GpuTextureHandle dst_tex, uint32_t dst_x, uint32_t dst_y,
                             uint32_t width, uint32_t height) override;
    void copyBufferToTexture2D(GpuBufferHandle src_buffer, uint64_t src_offset, uint32_t bytes_per_row,
                               GpuTextureHandle dst_tex, uint32_t width, uint32_t height) override;
    void copyBufferToTexture3D(GpuBufferHandle src_buffer, uint64_t src_offset, uint32_t bytes_per_row,
                               uint32_t bytes_per_image, GpuTextureHandle dst_tex,
                               uint32_t width, uint32_t height, uint32_t depth) override;
    void clearBuffer(GpuBufferHandle buffer, uint64_t offset, uint64_t size_bytes) override;

    // Used by the device's own uploads and readbacks.
    void copyBufferToRows(const std::shared_ptr<VulkanBuffer>& src, uint32_t row_texels,
                          const std::shared_ptr<VulkanTexture>& dst, uint32_t y, uint32_t rows);
    void copyRowsToBuffer(const std::shared_ptr<VulkanTexture>& src, uint32_t y, uint32_t rows,
                          const std::shared_ptr<VulkanBuffer>& dst, uint32_t row_texels);

    bool hadError() const noexcept { return had_error_; }

private:
    struct Touch { const GpuObject* object; bool write; };

    void fail(const std::string& why);
    /// Puts a barrier first if any of `touches` collides with work recorded since the last one.
    void synchronize(const std::vector<Touch>& touches);
    void keep(const GpuObjectRef& object) { sub_.refs.push_back(object); }
    /// Writes the descriptor set for one pass; null when a binding is missing or of the wrong kind.
    VkDescriptorSet bind(const VulkanPipeline& pipeline, const BindGroup& bindings, std::vector<Touch>& touches);
    void draw(GpuRenderPipelineHandle pipeline, GpuTextureHandle color_target, const BindGroup& bindings,
              bool whole, uint32_t x, uint32_t y, uint32_t w, uint32_t h);
    void copyBufferToImage(const std::shared_ptr<VulkanBuffer>& src, uint64_t src_offset,
                           uint32_t bytes_per_row, uint32_t rows_per_image,
                           const std::shared_ptr<VulkanTexture>& dst,
                           uint32_t y, uint32_t width, uint32_t height, uint32_t depth);

    VulkanDevice&                 dev_;
    Submission&                   sub_;
    std::vector<const GpuObject*> read_, written_;
    bool                          had_error_ = false;
};

class VulkanDevice final : public IGpuDevice {
public:
    explicit VulkanDevice(std::string shader_dir) : shader_dir_(std::move(shader_dir)) {}

    ~VulkanDevice() override {
        if (core_.device) {
            core_.vk.vkDeviceWaitIdle(core_.device);
            for (auto& s : in_flight_) free_.push_back(std::move(s));
            in_flight_.clear();
            for (auto& s : free_) destroySubmission(*s);
            free_.clear();
            pending_clears_.clear();
            upload_staging_.reset();
            readback_staging_.reset();
            textures_.clear();
            buffers_.clear();
            samplers_.clear();
            compute_pipelines_.clear();
            render_pipelines_.clear();
            shaders_.clear();
            for (auto& [key, pass] : render_passes_) core_.vk.vkDestroyRenderPass(core_.device, pass, nullptr);
            if (cache_) core_.vk.vkDestroyPipelineCache(core_.device, cache_, nullptr);
            core_.vk.vkDestroyDevice(core_.device, nullptr);
        }
        if (messenger_) {
            if (auto destroy = reinterpret_cast<PFN_vkDestroyDebugUtilsMessengerEXT>(
                    core_.vk.vkGetInstanceProcAddr(instance_, "vkDestroyDebugUtilsMessengerEXT"))) {
                destroy(instance_, messenger_, nullptr);
            }
        }
        if (instance_) core_.vk.vkDestroyInstance(instance_, nullptr);
    }

    /// Opens the best device. On failure `lastError()` says why the machine cannot run Vogel.
    bool open() {
        return createInstance() && chooseDevice() && createDevice();
    }

    GpuBackendKind backendKind() const noexcept override { return GpuBackendKind::Vulkan; }
    bool canRenderTo(PixelFormat format) const noexcept override {
        VkFormatProperties fp{};
        core_.vk.vkGetPhysicalDeviceFormatProperties(physical_, toVkFormat(format), &fp);
        return (fp.optimalTilingFeatures & VK_FORMAT_FEATURE_COLOR_ATTACHMENT_BIT) != 0;
    }
    std::string    deviceName() const override { return props_.deviceName; }

    // ── Textures ────────────────────────────────────────────────────────────────────────────────

    GpuTextureHandle createTexture(const TextureDesc& desc) override {
        if (!core_.device || desc.width == 0 || desc.height == 0 || desc.depth == 0) return {};
        const bool is3d = desc.dim == TextureDim::Tex3D;
        if (is3d) {
            const uint32_t limit = std::min(2048u, props_.limits.maxImageDimension3D);
            if (desc.width > limit || desc.height > limit || desc.depth > limit) return {};
        } else {
            const uint32_t limit = std::min(16384u, props_.limits.maxImageDimension2D);
            if (desc.depth > 1u) return {};
            if (desc.width > limit || desc.height > limit) {
                recordError("Texture " + std::to_string(desc.width) + "x" + std::to_string(desc.height) +
                            " is larger than this GPU's " + std::to_string(limit) + " pixel limit");
                return {};
            }
        }

        const VkFormat format = toVkFormat(desc.format);
        VkFormatProperties fp{};
        core_.vk.vkGetPhysicalDeviceFormatProperties(physical_, format, &fp);
        VkImageUsageFlags usage = VK_IMAGE_USAGE_TRANSFER_SRC_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT;
        VkFormatFeatureFlags needed = 0;
        if (hasUsage(desc.usage, TextureUsage::Sampled))      { usage |= VK_IMAGE_USAGE_SAMPLED_BIT;          needed |= VK_FORMAT_FEATURE_SAMPLED_IMAGE_BIT; }
        if (hasUsage(desc.usage, TextureUsage::Storage))      { usage |= VK_IMAGE_USAGE_STORAGE_BIT;          needed |= VK_FORMAT_FEATURE_STORAGE_IMAGE_BIT; }
        if (hasUsage(desc.usage, TextureUsage::RenderTarget)) { usage |= VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT; needed |= VK_FORMAT_FEATURE_COLOR_ATTACHMENT_BIT; }
        if ((fp.optimalTilingFeatures & needed) != needed) {
            recordError(std::string("This GPU cannot use ") + formatName(desc.format) + " for `" +
                        (desc.debug_label ? desc.debug_label : "texture") + "`");
            return {};
        }

        auto tex = std::make_shared<VulkanTexture>(core_);
        tex->desc = desc;
        VkImageCreateInfo ci{VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO};
        ci.imageType   = is3d ? VK_IMAGE_TYPE_3D : VK_IMAGE_TYPE_2D;
        ci.format      = format;
        ci.extent      = {desc.width, desc.height, is3d ? desc.depth : 1u};
        ci.mipLevels   = 1;
        ci.arrayLayers = 1;
        ci.samples     = VK_SAMPLE_COUNT_1_BIT;
        ci.tiling      = VK_IMAGE_TILING_OPTIMAL;
        ci.usage       = usage;
        ci.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
        if (core_.vk.vkCreateImage(core_.device, &ci, nullptr, &tex->image) != VK_SUCCESS) return {};
        VkMemoryRequirements req{};
        core_.vk.vkGetImageMemoryRequirements(core_.device, tex->image, &req);
        tex->memory = allocate(req, {VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT, 0});
        if (!tex->memory || core_.vk.vkBindImageMemory(core_.device, tex->image, tex->memory, 0) != VK_SUCCESS) return {};

        VkImageViewCreateInfo vi{VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO};
        vi.image            = tex->image;
        vi.viewType         = is3d ? VK_IMAGE_VIEW_TYPE_3D : VK_IMAGE_VIEW_TYPE_2D;
        vi.format           = format;
        vi.subresourceRange = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1};
        // Copies need no view, and Vulkan forbids one on an image that is only copied.
        if (needed != 0 && core_.vk.vkCreateImageView(core_.device, &vi, nullptr, &tex->view) != VK_SUCCESS) return {};

        if (hasUsage(desc.usage, TextureUsage::RenderTarget) && !is3d) {
            VkRenderPass pass = renderPass(desc.format, true);
            VkFramebufferCreateInfo fi{VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO};
            fi.renderPass      = pass;
            fi.attachmentCount = 1;
            fi.pAttachments    = &tex->view;
            fi.width           = desc.width;
            fi.height          = desc.height;
            fi.layers          = 1;
            if (!pass || core_.vk.vkCreateFramebuffer(core_.device, &fi, nullptr, &tex->framebuffer) != VK_SUCCESS) return {};
        }

        std::lock_guard<std::mutex> lk(mtx_);
        const uint64_t id = ++next_id_;
        tex->desc.debug_label = nullptr; // the caller's string need not outlive this call
        pending_clears_.push_back(tex);
        textures_[id] = std::move(tex);
        allocated_tex_bytes_ += desc.byteSize();
        peak_tex_bytes_ = std::max(peak_tex_bytes_, allocated_tex_bytes_ + allocated_buf_bytes_);
        return {id};
    }

    void destroyTexture(GpuTextureHandle handle) override {
        std::shared_ptr<VulkanTexture> dying; // freed outside the lock
        std::lock_guard<std::mutex> lk(mtx_);
        auto it = textures_.find(handle.id);
        if (it == textures_.end()) return;
        dying = std::move(it->second);
        textures_.erase(it);
        const uint64_t sz = dying->desc.byteSize();
        allocated_tex_bytes_ = (allocated_tex_bytes_ >= sz) ? (allocated_tex_bytes_ - sz) : 0;
        // Held by this and the list alone, it was never used and needs no clear. A submission being
        // recorded holds it too, and still needs the image out of its undefined layout.
        if (dying.use_count() == 2) std::erase(pending_clears_, dying);
    }

    TextureDesc textureDesc(GpuTextureHandle handle) const noexcept override {
        std::lock_guard<std::mutex> lk(mtx_);
        auto it = textures_.find(handle.id);
        if (it != textures_.end()) return it->second->desc;
        TextureDesc invalid{};
        invalid.width = invalid.height = invalid.depth = 0;
        return invalid;
    }

    /// No host shares Vulkan images with the engine yet; every caller uploads and reads back.
    GpuTextureHandle wrapExternalTexture(void* /*native_handle*/, const TextureDesc& /*desc*/) override { return {}; }

    // ── Buffers ─────────────────────────────────────────────────────────────────────────────────

    GpuBufferHandle createBuffer(const BufferDesc& desc) override {
        if (!core_.device || desc.size_bytes == 0 || desc.size_bytes > (2ull * 1024 * 1024 * 1024)) return {};
        auto buf = makeBuffer(desc.size_bytes, true);
        if (!buf) return {};
        std::memset(buf->mapped, 0, static_cast<size_t>(desc.size_bytes));
        buf->desc = desc;
        buf->desc.debug_label = nullptr;
        std::lock_guard<std::mutex> lk(mtx_);
        const uint64_t id = ++next_id_;
        buffers_[id] = std::move(buf);
        allocated_buf_bytes_ += desc.size_bytes;
        peak_tex_bytes_ = std::max(peak_tex_bytes_, allocated_tex_bytes_ + allocated_buf_bytes_);
        return {id};
    }

    void destroyBuffer(GpuBufferHandle handle) override {
        std::shared_ptr<VulkanBuffer> dying;
        std::lock_guard<std::mutex> lk(mtx_);
        auto it = buffers_.find(handle.id);
        if (it == buffers_.end()) return;
        dying = std::move(it->second);
        buffers_.erase(it);
        const uint64_t sz = dying->desc.size_bytes;
        allocated_buf_bytes_ = (allocated_buf_bytes_ >= sz) ? (allocated_buf_bytes_ - sz) : 0;
    }

    bool uploadBuffer(GpuBufferHandle handle, std::span<const uint8_t> data, uint64_t offset) override {
        auto buf = lookupBuffer(handle);
        if (!buf || offset > buf->desc.size_bytes || data.size() > buf->desc.size_bytes - offset) return false;
        std::memcpy(buf->mapped + offset, data.data(), data.size());
        return true;
    }

    bool readbackBuffer(GpuBufferHandle handle, std::span<uint8_t> dst, uint64_t offset) override {
        auto buf = lookupBuffer(handle);
        if (!buf || offset > buf->desc.size_bytes || dst.size() > buf->desc.size_bytes - offset) return false;
        std::memcpy(dst.data(), buf->mapped + offset, dst.size());
        return true;
    }

    // Host pictures go through a bounded staging buffer in bands of rows, so a 45 MP float picture
    // does not need a second copy of itself in memory.
    bool uploadTexture2D(GpuTextureHandle handle, std::span<const uint8_t> data, uint32_t bytes_per_row) override {
        auto tex = lookupTexture(handle);
        uint32_t bpr = 0, bpp = 0;
        if (!tex || !validRows(tex->desc, bytes_per_row, data.size(), bpr, bpp)) return false;
        std::lock_guard<std::mutex> slk(staging_mtx_);
        const uint32_t band = bandRows(bpr, tex->desc.height);
        auto stage = staging(upload_staging_, uint64_t{bpr} * band, false);
        if (!stage) return false;
        for (uint32_t y = 0; y < tex->desc.height; y += band) {
            const uint32_t rows = std::min(band, tex->desc.height - y);
            std::memcpy(stage->mapped, data.data() + size_t{bpr} * y, size_t{bpr} * rows);
            if (!submit(true, nullptr, [&](VulkanCommandEncoder& enc) {
                    enc.copyBufferToRows(stage, bpr / bpp, tex, y, rows);
                })) return false;
        }
        return true;
    }

    bool readbackTexture2D(GpuTextureHandle handle, std::span<uint8_t> dst, uint32_t bytes_per_row) override {
        auto tex = lookupTexture(handle);
        uint32_t bpr = 0, bpp = 0;
        if (!tex || !validRows(tex->desc, bytes_per_row, dst.size(), bpr, bpp)) return false;
        std::lock_guard<std::mutex> slk(staging_mtx_);
        const uint32_t band = bandRows(bpr, tex->desc.height);
        auto stage = staging(readback_staging_, uint64_t{bpr} * band, true);
        if (!stage) return false;
        const size_t rowBytes = size_t{tex->desc.width} * bpp;
        for (uint32_t y = 0; y < tex->desc.height; y += band) {
            const uint32_t rows = std::min(band, tex->desc.height - y);
            if (!submit(true, nullptr, [&](VulkanCommandEncoder& enc) {
                    enc.copyRowsToBuffer(tex, y, rows, stage, bpr / bpp);
                })) return false;
            if (rowBytes == bpr) {
                std::memcpy(dst.data() + size_t{bpr} * y, stage->mapped, size_t{bpr} * rows);
            } else {
                for (uint32_t r = 0; r < rows; ++r) {
                    std::memcpy(dst.data() + size_t{bpr} * (y + r), stage->mapped + size_t{bpr} * r, rowBytes);
                }
            }
        }
        return true;
    }

    // ── Samplers ────────────────────────────────────────────────────────────────────────────────

    GpuSamplerHandle createSampler(const SamplerDesc& desc) override {
        if (!core_.device) return {};
        auto s = std::make_shared<VulkanSampler>(core_);
        const VkFilter filter = desc.linear_filter ? VK_FILTER_LINEAR : VK_FILTER_NEAREST;
        const VkSamplerAddressMode mode = desc.clamp_to_edge ? VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE
                                                             : VK_SAMPLER_ADDRESS_MODE_REPEAT;
        VkSamplerCreateInfo ci{VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO};
        ci.magFilter = ci.minFilter = filter;
        ci.mipmapMode   = VK_SAMPLER_MIPMAP_MODE_NEAREST;
        ci.addressModeU = ci.addressModeV = ci.addressModeW = mode;
        if (core_.vk.vkCreateSampler(core_.device, &ci, nullptr, &s->sampler) != VK_SUCCESS) return {};
        std::lock_guard<std::mutex> lk(mtx_);
        const uint64_t id = ++next_id_;
        samplers_[id] = std::move(s);
        return {id};
    }

    void destroySampler(GpuSamplerHandle handle) override {
        std::lock_guard<std::mutex> lk(mtx_);
        samplers_.erase(handle.id);
    }

    // ── Pipelines ───────────────────────────────────────────────────────────────────────────────

    /// The saved cache carries its own header: some phone drivers crash on a cache written by an
    /// earlier version of themselves instead of refusing it, so ours is checked first.
    struct ArchiveHeader {
        uint32_t magic = 0x4B564D46u; // "FMVK"
        uint32_t version = 1;
        uint32_t vendor = 0, device = 0, driver = 0, reserved = 0;
        uint8_t  uuid[VK_UUID_SIZE] = {};
        uint64_t size = 0, hash = 0;
    };

    static uint64_t fnv1a(const uint8_t* p, size_t n) noexcept {
        uint64_t h = 1469598103934665603ull;
        for (size_t i = 0; i < n; ++i) h = (h ^ p[i]) * 1099511628211ull;
        return h;
    }

    ArchiveHeader archiveHeader() const {
        ArchiveHeader h;
        h.vendor = props_.vendorID;
        h.device = props_.deviceID;
        h.driver = props_.driverVersion;
        std::memcpy(h.uuid, props_.pipelineCacheUUID, VK_UUID_SIZE);
        return h;
    }

    bool loadBinaryArchive(const std::string& path) override {
        std::ifstream in(path, std::ios::binary);
        ArchiveHeader h, want = archiveHeader();
        if (!in || !in.read(reinterpret_cast<char*>(&h), sizeof(h))) return false;
        if (h.magic != want.magic || h.version != want.version || h.vendor != want.vendor ||
            h.device != want.device || h.driver != want.driver ||
            std::memcmp(h.uuid, want.uuid, VK_UUID_SIZE) != 0 || h.size > (256ull << 20)) {
            return false; // another GPU or driver: compile afresh
        }
        std::vector<uint8_t> bytes(static_cast<size_t>(h.size));
        if (!in.read(reinterpret_cast<char*>(bytes.data()), static_cast<std::streamsize>(bytes.size())) ||
            fnv1a(bytes.data(), bytes.size()) != h.hash) return false;
        VkPipelineCacheCreateInfo ci{VK_STRUCTURE_TYPE_PIPELINE_CACHE_CREATE_INFO};
        ci.initialDataSize = bytes.size();
        ci.pInitialData    = bytes.data();
        VkPipelineCache loaded = VK_NULL_HANDLE;
        if (core_.vk.vkCreatePipelineCache(core_.device, &ci, nullptr, &loaded) != VK_SUCCESS) return false;
        const VkResult merged = core_.vk.vkMergePipelineCaches(core_.device, cache_, 1, &loaded);
        core_.vk.vkDestroyPipelineCache(core_.device, loaded, nullptr);
        return merged == VK_SUCCESS;
    }

    bool saveBinaryArchive(const std::string& path) override {
        size_t size = 0;
        if (core_.vk.vkGetPipelineCacheData(core_.device, cache_, &size, nullptr) != VK_SUCCESS) return false;
        std::vector<uint8_t> bytes(size);
        if (core_.vk.vkGetPipelineCacheData(core_.device, cache_, &size, bytes.data()) != VK_SUCCESS) return false;
        ArchiveHeader h = archiveHeader();
        h.size = size;
        h.hash = fnv1a(bytes.data(), size);
        const std::string partial = path + ".partial";
        {
            std::ofstream out(partial, std::ios::binary | std::ios::trunc);
            out.write(reinterpret_cast<const char*>(&h), sizeof(h));
            out.write(reinterpret_cast<const char*>(bytes.data()), static_cast<std::streamsize>(size));
            if (!out) return false;
        }
#if defined(_WIN32)
        std::remove(path.c_str());
#endif
        return std::rename(partial.c_str(), path.c_str()) == 0;
    }

    GpuComputePipelineHandle createComputePipeline(std::string_view shader_stem, std::string_view entry_name,
                                                   bool fail_on_archive_miss) override
    {
        auto shader = loadShader(shader_stem);
        if (!shader) return {};
        auto p = std::make_shared<VulkanPipeline>(core_);
        p->name = std::string(shader_stem) + "::" + std::string(entry_name);
        if (!createLayouts(*p, shader->bindings, VK_SHADER_STAGE_COMPUTE_BIT)) return {};
        const uint64_t id = reserveId();
        const bool ok = compile([this, p, shader, id, entry = std::string(entry_name), fail_on_archive_miss] {
            VkComputePipelineCreateInfo ci{VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO};
            ci.flags  = archiveFlags(fail_on_archive_miss);
            ci.stage  = stageInfo(VK_SHADER_STAGE_COMPUTE_BIT, shader->module, entry.c_str());
            ci.layout = p->layout;
            const VkResult r = core_.vk.vkCreateComputePipelines(core_.device, cache_, 1, &ci, nullptr, &p->pipeline);
            if (r != VK_SUCCESS || !p->pipeline) {
                recordError("Compute pipeline `" + p->name + "` failed (VkResult " + std::to_string(r) + ")");
                return false;
            }
            std::lock_guard<std::mutex> lk(mtx_);
            compute_pipelines_[id] = p;
            return true;
        });
        return {ok ? id : 0};
    }

    GpuRenderPipelineHandle createFullscreenRenderPipeline(std::string_view vs_shader_stem, std::string_view vs_entry_name,
                                                           std::string_view fs_shader_stem, std::string_view fs_entry_name,
                                                           PixelFormat target_format, bool fail_on_archive_miss) override
    {
        auto vs = loadShader(vs_shader_stem);
        auto fs = loadShader(fs_shader_stem);
        if (!vs || !fs) return {};
        if (!canRenderTo(target_format)) {
            recordError(std::string("This GPU cannot draw into ") + formatName(target_format));
            return {};
        }
        VkRenderPass pass = renderPass(target_format, true);
        if (!pass) return {};
        auto p = std::make_shared<VulkanPipeline>(core_);
        p->name = std::string(fs_shader_stem) + "::" + std::string(fs_entry_name);
        p->target_format = target_format;
        if (!vs->bindings.empty() || !createLayouts(*p, fs->bindings, VK_SHADER_STAGE_FRAGMENT_BIT)) return {};
        const uint64_t id = reserveId();
        const bool ok = compile([this, p, vs, fs, pass, id, vsEntry = std::string(vs_entry_name),
                                 fsEntry = std::string(fs_entry_name), fail_on_archive_miss] {
            const VkPipelineShaderStageCreateInfo stages[2] = {
                stageInfo(VK_SHADER_STAGE_VERTEX_BIT, vs->module, vsEntry.c_str()),
                stageInfo(VK_SHADER_STAGE_FRAGMENT_BIT, fs->module, fsEntry.c_str()),
            };
            VkPipelineVertexInputStateCreateInfo input{VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO};
            VkPipelineInputAssemblyStateCreateInfo assembly{VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO};
            assembly.topology = VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST;
            VkPipelineViewportStateCreateInfo viewport{VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO};
            viewport.viewportCount = 1;
            viewport.scissorCount  = 1;
            VkPipelineRasterizationStateCreateInfo raster{VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO};
            raster.polygonMode = VK_POLYGON_MODE_FILL;
            raster.cullMode    = VK_CULL_MODE_NONE;
            raster.lineWidth   = 1.0f;
            VkPipelineMultisampleStateCreateInfo multisample{VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO};
            multisample.rasterizationSamples = VK_SAMPLE_COUNT_1_BIT;
            VkPipelineColorBlendAttachmentState attachment{};
            attachment.colorWriteMask = VK_COLOR_COMPONENT_R_BIT | VK_COLOR_COMPONENT_G_BIT |
                                        VK_COLOR_COMPONENT_B_BIT | VK_COLOR_COMPONENT_A_BIT;
            VkPipelineColorBlendStateCreateInfo blend{VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO};
            blend.attachmentCount = 1;
            blend.pAttachments    = &attachment;
            const VkDynamicState dynamics[2] = {VK_DYNAMIC_STATE_VIEWPORT, VK_DYNAMIC_STATE_SCISSOR};
            VkPipelineDynamicStateCreateInfo dynamic{VK_STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO};
            dynamic.dynamicStateCount = 2;
            dynamic.pDynamicStates    = dynamics;

            VkGraphicsPipelineCreateInfo ci{VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO};
            ci.flags               = archiveFlags(fail_on_archive_miss);
            ci.stageCount          = 2;
            ci.pStages             = stages;
            ci.pVertexInputState   = &input;
            ci.pInputAssemblyState = &assembly;
            ci.pViewportState      = &viewport;
            ci.pRasterizationState = &raster;
            ci.pMultisampleState   = &multisample;
            ci.pColorBlendState    = &blend;
            ci.pDynamicState       = &dynamic;
            ci.layout              = p->layout;
            ci.renderPass          = pass;
            const VkResult r = core_.vk.vkCreateGraphicsPipelines(core_.device, cache_, 1, &ci, nullptr, &p->pipeline);
            if (r != VK_SUCCESS || !p->pipeline) {
                recordError("Render pipeline `" + p->name + "` failed (VkResult " + std::to_string(r) + ")");
                return false;
            }
            std::lock_guard<std::mutex> lk(mtx_);
            render_pipelines_[id] = p;
            return true;
        });
        return {ok ? id : 0};
    }

    void beginPipelineBatch() override { batching_ = true; }

    bool endPipelineBatch() override {
        batching_ = false;
        std::vector<std::function<bool()>> jobs;
        jobs.swap(batch_);
        if (jobs.empty()) return true;
        std::atomic<size_t> next{0};
        std::atomic<bool>   ok{true};
        const auto drain = [&] {
            for (size_t i = next++; i < jobs.size(); i = next++) {
                if (!jobs[i]()) ok = false;
            }
        };
        // A phone's driver compiles mostly one at a time however many threads ask, and each one that waits
        // holds memory.
#if defined(__ANDROID__)
        constexpr unsigned kMaxWorkers = 4u;
#else
        constexpr unsigned kMaxWorkers = 8u;
#endif
        const size_t workers = std::min<size_t>(jobs.size(), std::clamp(std::thread::hardware_concurrency(), 1u, kMaxWorkers));
        std::vector<std::thread> threads;
        for (size_t i = 1; i < workers; ++i) threads.emplace_back(drain);
        drain();
        for (auto& t : threads) t.join();
        return ok;
    }

    // ── Submission ──────────────────────────────────────────────────────────────────────────────

    bool submitAndWait(const std::function<void(IGpuCommandEncoder&)>& record, DispatchStats* out_stats) override {
        return submit(true, out_stats, [&](VulkanCommandEncoder& enc) { record(enc); });
    }

    bool submitOnQueue(void* external_queue, bool wait_for_completion,
                       const std::function<void(IGpuCommandEncoder&)>& record, DispatchStats* out_stats) override {
        if (external_queue) {
            recordError("The Vulkan backend submits on its own queue only");
            return false;
        }
        return submit(wait_for_completion, out_stats, [&](VulkanCommandEncoder& enc) { record(enc); });
    }

    void trimScratch() override {
        {
            std::lock_guard<std::mutex> slk(staging_mtx_);
            upload_staging_.reset();
            readback_staging_.reset();
        }
        std::vector<std::unique_ptr<Submission>> idle;
        {
            std::lock_guard<std::mutex> lk(submit_mtx_);
            reclaimLocked();
            idle.swap(free_);
        }
        for (auto& s : idle) destroySubmission(*s);
    }

    uint64_t allocatedTextureBytes() const noexcept override { std::lock_guard<std::mutex> lk(mtx_); return allocated_tex_bytes_; }
    uint64_t allocatedBufferBytes() const noexcept override  { std::lock_guard<std::mutex> lk(mtx_); return allocated_buf_bytes_; }
    uint64_t peakTextureBytes() const noexcept override      { std::lock_guard<std::mutex> lk(mtx_); return peak_tex_bytes_; }
    void     resetPeakTextureBytes() noexcept override {
        std::lock_guard<std::mutex> lk(mtx_);
        peak_tex_bytes_ = allocated_tex_bytes_ + allocated_buf_bytes_;
    }
    std::string lastError() const override { std::lock_guard<std::mutex> lk(error_mtx_); return last_error_; }
    void        clearLastError() override  { std::lock_guard<std::mutex> lk(error_mtx_); last_error_.clear(); }

    // ── For the encoder ─────────────────────────────────────────────────────────────────────────

    const VkApi& vk() const noexcept { return core_.vk; }
    VkDevice     device() const noexcept { return core_.device; }
    const VkPhysicalDeviceLimits& limits() const noexcept { return props_.limits; }

    std::shared_ptr<VulkanTexture> lookupTexture(GpuTextureHandle h) const { return find(textures_, h.id); }
    std::shared_ptr<VulkanBuffer>  lookupBuffer(GpuBufferHandle h) const { return find(buffers_, h.id); }
    std::shared_ptr<VulkanSampler> lookupSampler(GpuSamplerHandle h) const { return find(samplers_, h.id); }
    std::shared_ptr<VulkanPipeline> lookupCompute(GpuComputePipelineHandle h) const { return find(compute_pipelines_, h.id); }
    std::shared_ptr<VulkanPipeline> lookupRender(GpuRenderPipelineHandle h) const { return find(render_pipelines_, h.id); }

    void recordError(const std::string& msg) {
        std::cerr << "[FilmCompute/Vulkan] " << msg << "\n";
        std::lock_guard<std::mutex> lk(error_mtx_);
        if (last_error_.empty()) last_error_ = msg;
    }

    /// One pass per format and load behaviour. The two behaviours are compatible, so a framebuffer or
    /// pipeline made for one works with the other.
    VkRenderPass renderPass(PixelFormat format, bool keep_contents) {
        std::lock_guard<std::mutex> lk(pass_mtx_);
        const uint32_t key = static_cast<uint32_t>(format) * 2u + (keep_contents ? 1u : 0u);
        if (auto it = render_passes_.find(key); it != render_passes_.end()) return it->second;
        VkAttachmentDescription a{};
        a.format         = toVkFormat(format);
        a.samples        = VK_SAMPLE_COUNT_1_BIT;
        a.loadOp         = keep_contents ? VK_ATTACHMENT_LOAD_OP_LOAD : VK_ATTACHMENT_LOAD_OP_DONT_CARE;
        a.storeOp        = VK_ATTACHMENT_STORE_OP_STORE;
        a.stencilLoadOp  = VK_ATTACHMENT_LOAD_OP_DONT_CARE;
        a.stencilStoreOp = VK_ATTACHMENT_STORE_OP_DONT_CARE;
        a.initialLayout  = keep_contents ? VK_IMAGE_LAYOUT_GENERAL : VK_IMAGE_LAYOUT_UNDEFINED;
        a.finalLayout    = VK_IMAGE_LAYOUT_GENERAL;
        const VkAttachmentReference ref{0, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL};
        VkSubpassDescription sub{};
        sub.pipelineBindPoint    = VK_PIPELINE_BIND_POINT_GRAPHICS;
        sub.colorAttachmentCount = 1;
        sub.pColorAttachments    = &ref;
        VkSubpassDependency deps[2]{};
        deps[0].srcSubpass    = VK_SUBPASS_EXTERNAL;
        deps[0].dstSubpass    = 0;
        deps[0].srcStageMask  = VK_PIPELINE_STAGE_ALL_COMMANDS_BIT;
        deps[0].dstStageMask  = VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT | VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT;
        deps[0].srcAccessMask = VK_ACCESS_MEMORY_WRITE_BIT;
        deps[0].dstAccessMask = VK_ACCESS_SHADER_READ_BIT | VK_ACCESS_UNIFORM_READ_BIT |
                                VK_ACCESS_COLOR_ATTACHMENT_READ_BIT | VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT;
        deps[1].srcSubpass    = 0;
        deps[1].dstSubpass    = VK_SUBPASS_EXTERNAL;
        deps[1].srcStageMask  = VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT | VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT;
        deps[1].dstStageMask  = VK_PIPELINE_STAGE_ALL_COMMANDS_BIT;
        deps[1].srcAccessMask = VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT;
        deps[1].dstAccessMask = VK_ACCESS_MEMORY_READ_BIT | VK_ACCESS_MEMORY_WRITE_BIT;
        VkRenderPassCreateInfo ci{VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO};
        ci.attachmentCount = 1;
        ci.pAttachments    = &a;
        ci.subpassCount    = 1;
        ci.pSubpasses      = &sub;
        ci.dependencyCount = 2;
        ci.pDependencies   = deps;
        VkRenderPass pass = VK_NULL_HANDLE;
        if (core_.vk.vkCreateRenderPass(core_.device, &ci, nullptr, &pass) != VK_SUCCESS) return VK_NULL_HANDLE;
        render_passes_[key] = pass;
        return pass;
    }

    VkDescriptorSet allocateSet(Submission& s, VkDescriptorSetLayout layout) {
        VkDescriptorSetAllocateInfo ai{VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO};
        ai.descriptorSetCount = 1;
        ai.pSetLayouts        = &layout;
        for (;;) {
            const bool fresh = s.set_pool_index >= s.set_pools.size();
            if (fresh) {
                const VkDescriptorPoolSize sizes[] = {
                    {VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, kSetsPerPool * 4u},
                    {VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, kSetsPerPool * 8u},
                    {VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE,  kSetsPerPool * 8u},
                    {VK_DESCRIPTOR_TYPE_STORAGE_IMAGE,  kSetsPerPool * 4u},
                    {VK_DESCRIPTOR_TYPE_SAMPLER,        kSetsPerPool * 2u},
                };
                VkDescriptorPoolCreateInfo ci{VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO};
                ci.maxSets       = kSetsPerPool;
                ci.poolSizeCount = static_cast<uint32_t>(std::size(sizes));
                ci.pPoolSizes    = sizes;
                VkDescriptorPool pool = VK_NULL_HANDLE;
                if (core_.vk.vkCreateDescriptorPool(core_.device, &ci, nullptr, &pool) != VK_SUCCESS) return VK_NULL_HANDLE;
                s.set_pools.push_back(pool);
            }
            ai.descriptorPool = s.set_pools[s.set_pool_index];
            VkDescriptorSet set = VK_NULL_HANDLE;
            if (core_.vk.vkAllocateDescriptorSets(core_.device, &ai, &set) == VK_SUCCESS) return set;
            if (fresh) return VK_NULL_HANDLE;
            ++s.set_pool_index;
        }
    }

    /// Copies small constants into the submission's arena.
    bool snapshot(Submission& s, const void* data, uint32_t size, VkDescriptorBufferInfo& out) {
        const VkDeviceSize align  = std::max<VkDeviceSize>({props_.limits.minUniformBufferOffsetAlignment,
                                                            props_.limits.minStorageBufferOffsetAlignment, 16u});
        const VkDeviceSize padded = (VkDeviceSize{size} + 15u) & ~VkDeviceSize{15u};
        VkDeviceSize at = (s.arena_offset + align - 1u) / align * align;
        if (s.arena_index < s.arena.size() && at + padded > kArenaChunkBytes) { ++s.arena_index; at = 0; }
        if (s.arena_index >= s.arena.size()) {
            auto chunk = makeBuffer(kArenaChunkBytes, false);
            if (!chunk) return false;
            s.arena.push_back(std::move(chunk));
            at = 0;
        }
        const auto& chunk = s.arena[s.arena_index];
        std::memcpy(chunk->mapped + at, data, size);
        std::memset(chunk->mapped + at + size, 0, static_cast<size_t>(padded - size));
        s.arena_offset = at + padded;
        out = {chunk->buffer, at, padded};
        return true;
    }

private:
    template <class Map>
    typename Map::mapped_type find(const Map& map, uint64_t id) const {
        std::lock_guard<std::mutex> lk(mtx_);
        auto it = map.find(id);
        return it != map.end() ? it->second : nullptr;
    }

    // ── Opening a device ────────────────────────────────────────────────────────────────────────

    static VKAPI_ATTR VkBool32 VKAPI_CALL onValidation(VkDebugUtilsMessageSeverityFlagBitsEXT severity,
                                                       VkDebugUtilsMessageTypeFlagsEXT,
                                                       const VkDebugUtilsMessengerCallbackDataEXT* data, void* self) {
        const std::string text = std::string("validation: ") + (data && data->pMessage ? data->pMessage : "?");
        if (severity & VK_DEBUG_UTILS_MESSAGE_SEVERITY_ERROR_BIT_EXT) static_cast<VulkanDevice*>(self)->recordError(text);
        else std::cerr << "[FilmCompute/Vulkan] " << text << "\n";
        return VK_FALSE;
    }

    bool createInstance() {
        auto& vk = core_.vk;
        vk.vkGetInstanceProcAddr = loadVulkanLibrary();
        if (!vk.vkGetInstanceProcAddr) { recordError("No Vulkan driver is installed"); return false; }
#define FILM_VK_LOAD(name) vk.name = reinterpret_cast<PFN_##name>(vk.vkGetInstanceProcAddr(nullptr, #name));
        FILM_VK_GLOBAL_FUNCTIONS(FILM_VK_LOAD)
#undef FILM_VK_LOAD
        if (!vk.vkCreateInstance || !vk.vkEnumerateInstanceExtensionProperties) { recordError("The Vulkan driver is incomplete"); return false; }

        uint32_t n = 0;
        vk.vkEnumerateInstanceExtensionProperties(nullptr, &n, nullptr);
        std::vector<VkExtensionProperties> exts(n);
        vk.vkEnumerateInstanceExtensionProperties(nullptr, &n, exts.data());
        const auto has = [&](const char* name) {
            return std::any_of(exts.begin(), exts.end(), [&](const auto& e) { return std::strcmp(e.extensionName, name) == 0; });
        };

        std::vector<const char*> enabled, layers;
        VkInstanceCreateFlags flags = 0;
        if (has(VK_KHR_PORTABILITY_ENUMERATION_EXTENSION_NAME)) {
            enabled.push_back(VK_KHR_PORTABILITY_ENUMERATION_EXTENSION_NAME);
            flags |= VK_INSTANCE_CREATE_ENUMERATE_PORTABILITY_BIT_KHR;
        }
        const char* wantValidation = std::getenv("FILM_VULKAN_VALIDATION");
        const bool validation = wantValidation && wantValidation[0] == '1';
        if (validation) {
            layers.push_back("VK_LAYER_KHRONOS_validation");
            enabled.push_back(VK_EXT_DEBUG_UTILS_EXTENSION_NAME);
        }

        // Passes that lack a barrier between them can still draw the right picture on the GPU at hand, so
        // the layer is asked to look for that too, following what each shader reads and writes.
        const VkBool32 on = VK_TRUE;
        const char* layer = "VK_LAYER_KHRONOS_validation";
        const VkLayerSettingEXT settings[] = {
            {layer, "validate_sync", VK_LAYER_SETTING_TYPE_BOOL32_EXT, 1, &on},
            {layer, "syncval_shader_accesses_heuristic", VK_LAYER_SETTING_TYPE_BOOL32_EXT, 1, &on},
        };
        VkLayerSettingsCreateInfoEXT layerSettings{VK_STRUCTURE_TYPE_LAYER_SETTINGS_CREATE_INFO_EXT};
        layerSettings.settingCount = static_cast<uint32_t>(std::size(settings));
        layerSettings.pSettings    = settings;

        VkApplicationInfo app{VK_STRUCTURE_TYPE_APPLICATION_INFO};
        app.pApplicationName = "Fotufilm";
        app.pEngineName      = "Vogel";
        app.apiVersion       = VK_API_VERSION_1_1;
        VkInstanceCreateInfo ci{VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO};
        ci.pNext                   = validation ? &layerSettings : nullptr;
        ci.flags                   = flags;
        ci.pApplicationInfo        = &app;
        ci.enabledLayerCount       = static_cast<uint32_t>(layers.size());
        ci.ppEnabledLayerNames     = layers.data();
        ci.enabledExtensionCount   = static_cast<uint32_t>(enabled.size());
        ci.ppEnabledExtensionNames = enabled.data();
        const VkResult r = vk.vkCreateInstance(&ci, nullptr, &instance_);
        if (r != VK_SUCCESS) {
            instance_ = VK_NULL_HANDLE;
            recordError("Vulkan would not start (VkResult " + std::to_string(r) + ")");
            return false;
        }
        bool complete = true;
#define FILM_VK_LOAD(name)                                                                    \
        vk.name = reinterpret_cast<PFN_##name>(vk.vkGetInstanceProcAddr(instance_, #name));   \
        complete = complete && vk.name != nullptr;
        FILM_VK_INSTANCE_FUNCTIONS(FILM_VK_LOAD)
#undef FILM_VK_LOAD
        if (!complete) { recordError("The Vulkan driver is older than Vulkan 1.1"); return false; }

        if (validation) {
            if (auto create = reinterpret_cast<PFN_vkCreateDebugUtilsMessengerEXT>(
                    vk.vkGetInstanceProcAddr(instance_, "vkCreateDebugUtilsMessengerEXT"))) {
                VkDebugUtilsMessengerCreateInfoEXT mi{VK_STRUCTURE_TYPE_DEBUG_UTILS_MESSENGER_CREATE_INFO_EXT};
                mi.messageSeverity = VK_DEBUG_UTILS_MESSAGE_SEVERITY_WARNING_BIT_EXT | VK_DEBUG_UTILS_MESSAGE_SEVERITY_ERROR_BIT_EXT;
                mi.messageType     = VK_DEBUG_UTILS_MESSAGE_TYPE_VALIDATION_BIT_EXT | VK_DEBUG_UTILS_MESSAGE_TYPE_PERFORMANCE_BIT_EXT;
                mi.pfnUserCallback = onValidation;
                mi.pUserData       = this;
                create(instance_, &mi, nullptr, &messenger_);
            }
        }
        return true;
    }

    /// What Vogel's shaders need, which is WebGPU's baseline. Empty when the device has it all.
    static std::string missingRequirement(const VkPhysicalDeviceProperties& p) {
        const auto& l = p.limits;
        if (p.apiVersion < VK_API_VERSION_1_1)              return "its driver is older than Vulkan 1.1";
        if (l.maxComputeWorkGroupInvocations < 256u ||
            l.maxComputeWorkGroupSize[0] < 256u)            return "its compute workgroups are smaller than 256";
        if (l.maxComputeSharedMemorySize < 16384u)          return "it has less than 16 KB of shared compute memory";
        if (l.maxPerStageDescriptorStorageBuffers < 8u ||
            l.maxPerStageDescriptorSampledImages < 16u ||
            l.maxPerStageDescriptorStorageImages < 4u)      return "it binds too few buffers or textures at once";
        if (l.maxImageDimension2D < 8192u)                  return "its textures are smaller than 8192 pixels";
        return {};
    }

    bool chooseDevice() {
        auto& vk = core_.vk;
        uint32_t n = 0;
        vk.vkEnumeratePhysicalDevices(instance_, &n, nullptr);
        std::vector<VkPhysicalDevice> all(n);
        if (n) vk.vkEnumeratePhysicalDevices(instance_, &n, all.data());

        // FILM_VULKAN_DEVICE picks by part of the name. A software rasterizer is only for tests: it is
        // slower than the CPU engine the app falls back to.
        const char* named    = std::getenv("FILM_VULKAN_DEVICE");
        const char* software = std::getenv("FILM_VULKAN_ALLOW_SOFTWARE");
        const bool  allowSoftware = (software && software[0] == '1') || (named && named[0]);
        int best = -1;
        std::string refused;
        for (VkPhysicalDevice pd : all) {
            VkPhysicalDeviceProperties p{};
            vk.vkGetPhysicalDeviceProperties(pd, &p);
            int rank = 0;
            switch (p.deviceType) {
                case VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU:   rank = 4; break;
                case VK_PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU: rank = 3; break;
                case VK_PHYSICAL_DEVICE_TYPE_VIRTUAL_GPU:    rank = 2; break;
                case VK_PHYSICAL_DEVICE_TYPE_CPU:            rank = 0; break;
                default:                                     rank = 1; break;
            }
            if (named && named[0] && !std::strstr(p.deviceName, named)) continue;
            if (rank == 0 && !allowSoftware) { refused += std::string(" ") + p.deviceName + " is a software renderer."; continue; }
            if (const std::string why = missingRequirement(p); !why.empty()) {
                refused += std::string(" ") + p.deviceName + " cannot run Vogel: " + why + ".";
                continue;
            }
            uint32_t qn = 0;
            vk.vkGetPhysicalDeviceQueueFamilyProperties(pd, &qn, nullptr);
            std::vector<VkQueueFamilyProperties> families(qn);
            vk.vkGetPhysicalDeviceQueueFamilyProperties(pd, &qn, families.data());
            constexpr VkQueueFlags kNeeds = VK_QUEUE_GRAPHICS_BIT | VK_QUEUE_COMPUTE_BIT;
            for (uint32_t q = 0; q < qn; ++q) {
                if ((families[q].queueFlags & kNeeds) != kNeeds) continue;
                if (rank > best) {
                    best            = rank;
                    physical_       = pd;
                    props_          = p;
                    queue_family_   = q;
                    timestamp_bits_ = families[q].timestampValidBits;
                }
                break;
            }
        }
        if (!physical_) {
            recordError("No Vulkan GPU can run Vogel." + refused);
            return false;
        }
        vk.vkGetPhysicalDeviceMemoryProperties(physical_, &memory_);
        return true;
    }

    bool createDevice() {
        auto& vk = core_.vk;
        uint32_t n = 0;
        vk.vkEnumerateDeviceExtensionProperties(physical_, nullptr, &n, nullptr);
        std::vector<VkExtensionProperties> exts(n);
        vk.vkEnumerateDeviceExtensionProperties(physical_, nullptr, &n, exts.data());
        const auto has = [&](const char* name) {
            return std::any_of(exts.begin(), exts.end(), [&](const auto& e) { return std::strcmp(e.extensionName, name) == 0; });
        };
        std::vector<const char*> enabled;
        if (has("VK_KHR_portability_subset")) enabled.push_back("VK_KHR_portability_subset");

        // Lets fail_on_archive_miss mean what it says; without it a miss compiles instead.
        VkPhysicalDevicePipelineCreationCacheControlFeatures cacheControl{
            VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PIPELINE_CREATION_CACHE_CONTROL_FEATURES};
        if (has(VK_EXT_PIPELINE_CREATION_CACHE_CONTROL_EXTENSION_NAME)) {
            VkPhysicalDeviceFeatures2 f2{VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2};
            f2.pNext = &cacheControl;
            vk.vkGetPhysicalDeviceFeatures2(physical_, &f2);
            cache_control_ = cacheControl.pipelineCreationCacheControl == VK_TRUE;
            if (cache_control_) enabled.push_back(VK_EXT_PIPELINE_CREATION_CACHE_CONTROL_EXTENSION_NAME);
        }

        const float priority = 1.0f;
        VkDeviceQueueCreateInfo qi{VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO};
        qi.queueFamilyIndex = queue_family_;
        qi.queueCount       = 1;
        qi.pQueuePriorities = &priority;
        VkDeviceCreateInfo ci{VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO};
        ci.pNext                   = cache_control_ ? &cacheControl : nullptr;
        ci.queueCreateInfoCount    = 1;
        ci.pQueueCreateInfos       = &qi;
        ci.enabledExtensionCount   = static_cast<uint32_t>(enabled.size());
        ci.ppEnabledExtensionNames = enabled.data();
        const VkResult r = vk.vkCreateDevice(physical_, &ci, nullptr, &core_.device);
        if (r != VK_SUCCESS) {
            core_.device = VK_NULL_HANDLE;
            recordError(std::string(props_.deviceName) + " would not open (VkResult " + std::to_string(r) + ")");
            return false;
        }
        bool complete = true;
#define FILM_VK_LOAD(name)                                                                      \
        vk.name = reinterpret_cast<PFN_##name>(vk.vkGetDeviceProcAddr(core_.device, #name));    \
        complete = complete && vk.name != nullptr;
        FILM_VK_DEVICE_FUNCTIONS(FILM_VK_LOAD)
#undef FILM_VK_LOAD
        if (!complete) { recordError("The Vulkan driver is incomplete"); return false; }
        vk.vkGetDeviceQueue(core_.device, queue_family_, 0, &queue_);
        VkPipelineCacheCreateInfo pi{VK_STRUCTURE_TYPE_PIPELINE_CACHE_CREATE_INFO};
        return vk.vkCreatePipelineCache(core_.device, &pi, nullptr, &cache_) == VK_SUCCESS;
    }

    // ── Memory ──────────────────────────────────────────────────────────────────────────────────

    /// Allocates from the first memory type that has all of one of `wanted`, tried in order.
    VkDeviceMemory allocate(const VkMemoryRequirements& req, std::initializer_list<VkMemoryPropertyFlags> wanted) {
        for (VkMemoryPropertyFlags flags : wanted) {
            for (uint32_t i = 0; i < memory_.memoryTypeCount; ++i) {
                if (!(req.memoryTypeBits & (1u << i))) continue;
                if ((memory_.memoryTypes[i].propertyFlags & flags) != flags) continue;
                VkMemoryAllocateInfo ai{VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO};
                ai.allocationSize  = req.size;
                ai.memoryTypeIndex = i;
                VkDeviceMemory mem = VK_NULL_HANDLE;
                if (core_.vk.vkAllocateMemory(core_.device, &ai, nullptr, &mem) == VK_SUCCESS) return mem;
            }
        }
        recordError("The GPU is out of memory (" + std::to_string(req.size >> 20) + " MB wanted)");
        return VK_NULL_HANDLE;
    }

    /// A buffer the CPU has mapped for its whole life. `cached` for one the CPU also reads.
    std::shared_ptr<VulkanBuffer> makeBuffer(VkDeviceSize size, bool cached) {
        auto buf = std::make_shared<VulkanBuffer>(core_);
        VkBufferCreateInfo ci{VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO};
        ci.size  = (size + 3u) & ~VkDeviceSize{3u};
        ci.usage = VK_BUFFER_USAGE_UNIFORM_BUFFER_BIT | VK_BUFFER_USAGE_STORAGE_BUFFER_BIT |
                   VK_BUFFER_USAGE_TRANSFER_SRC_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT;
        ci.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
        if (core_.vk.vkCreateBuffer(core_.device, &ci, nullptr, &buf->buffer) != VK_SUCCESS) return nullptr;
        VkMemoryRequirements req{};
        core_.vk.vkGetBufferMemoryRequirements(core_.device, buf->buffer, &req);
        constexpr VkMemoryPropertyFlags kHost  = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
        constexpr VkMemoryPropertyFlags kLocal = VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT;
        constexpr VkMemoryPropertyFlags kCached = VK_MEMORY_PROPERTY_HOST_CACHED_BIT;
        buf->memory = cached ? allocate(req, {kHost | kLocal | kCached, kHost | kCached, kHost})
                             : allocate(req, {kHost | kLocal, kHost});
        if (!buf->memory || core_.vk.vkBindBufferMemory(core_.device, buf->buffer, buf->memory, 0) != VK_SUCCESS) return nullptr;
        void* mapped = nullptr;
        if (core_.vk.vkMapMemory(core_.device, buf->memory, 0, VK_WHOLE_SIZE, 0, &mapped) != VK_SUCCESS) return nullptr;
        buf->mapped          = static_cast<uint8_t*>(mapped);
        buf->desc.size_bytes = size;
        return buf;
    }

    std::shared_ptr<VulkanBuffer> staging(std::shared_ptr<VulkanBuffer>& slot, uint64_t bytes, bool cached) {
        if (!slot || slot->desc.size_bytes < bytes) { slot.reset(); slot = makeBuffer(bytes, cached); }
        return slot;
    }

    static uint32_t bandRows(uint32_t bytes_per_row, uint32_t height) noexcept {
        return static_cast<uint32_t>(std::clamp<uint64_t>(kStagingChunkBytes / bytes_per_row, 1u, height));
    }

    static bool validRows(const TextureDesc& d, uint32_t bytes_per_row, size_t have, uint32_t& bpr, uint32_t& bpp) noexcept {
        bpp = bytesPerPixel(d.format);
        const uint32_t minRow = d.width * bpp;
        bpr = bytes_per_row ? bytes_per_row : minRow;
        return d.dim == TextureDim::Tex2D && bpp != 0 && bpr >= minRow && bpr <= 16384u * bpp && bpr % bpp == 0 &&
               uint64_t{bpr} * d.height <= have;
    }

    // ── Shaders and layouts ─────────────────────────────────────────────────────────────────────

    std::shared_ptr<VulkanShader> loadShader(std::string_view stem) {
        std::string key(stem);
        {
            std::lock_guard<std::mutex> lk(mtx_);
            if (auto it = shaders_.find(key); it != shaders_.end()) return it->second;
        }
        const std::string path = shader_dir_ + "/" + key + ".spv";
        std::ifstream in(path, std::ios::binary | std::ios::ate);
        const std::streamoff bytes = in ? static_cast<std::streamoff>(in.tellg()) : 0;
        if (bytes < 20 || bytes % 4 != 0) { recordError("Failed to load `" + path + "`"); return nullptr; }
        std::vector<uint32_t> code(static_cast<size_t>(bytes) / 4u);
        in.seekg(0);
        in.read(reinterpret_cast<char*>(code.data()), bytes);
        auto shader = std::make_shared<VulkanShader>(core_);
        std::string err;
        if (!in || !reflectSpirv(code, shader->bindings, err)) { recordError("`" + path + "`: " + err); return nullptr; }
        VkShaderModuleCreateInfo ci{VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO};
        ci.codeSize = static_cast<size_t>(bytes);
        ci.pCode    = code.data();
        if (core_.vk.vkCreateShaderModule(core_.device, &ci, nullptr, &shader->module) != VK_SUCCESS) {
            recordError("The driver refused `" + path + "`");
            return nullptr;
        }
        std::lock_guard<std::mutex> lk(mtx_);
        return shaders_.try_emplace(key, shader).first->second;
    }

    bool createLayouts(VulkanPipeline& p, const std::vector<ShaderBinding>& bindings, VkShaderStageFlags stage) {
        p.bindings = bindings;
        std::vector<VkDescriptorSetLayoutBinding> entries;
        for (const auto& b : bindings) entries.push_back({b.binding, b.type, 1u, stage, nullptr});
        VkDescriptorSetLayoutCreateInfo si{VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO};
        si.bindingCount = static_cast<uint32_t>(entries.size());
        si.pBindings    = entries.data();
        if (core_.vk.vkCreateDescriptorSetLayout(core_.device, &si, nullptr, &p.set_layout) != VK_SUCCESS) return false;
        VkPipelineLayoutCreateInfo pi{VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO};
        pi.setLayoutCount = 1;
        pi.pSetLayouts    = &p.set_layout;
        return core_.vk.vkCreatePipelineLayout(core_.device, &pi, nullptr, &p.layout) == VK_SUCCESS;
    }

    static VkPipelineShaderStageCreateInfo stageInfo(VkShaderStageFlagBits stage, VkShaderModule module, const char* entry) {
        VkPipelineShaderStageCreateInfo s{VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO};
        s.stage  = stage;
        s.module = module;
        s.pName  = entry;
        return s;
    }

    VkPipelineCreateFlags archiveFlags(bool fail_on_archive_miss) const noexcept {
        return (fail_on_archive_miss && cache_control_) ? VK_PIPELINE_CREATE_FAIL_ON_PIPELINE_COMPILE_REQUIRED_BIT : 0u;
    }

    uint64_t reserveId() { std::lock_guard<std::mutex> lk(mtx_); return ++next_id_; }

    bool compile(std::function<bool()> work) {
        if (!batching_) return work();
        batch_.push_back(std::move(work));
        return true;
    }

    // ── Submissions ─────────────────────────────────────────────────────────────────────────────

    std::unique_ptr<Submission> createSubmission() {
        auto& vk = core_.vk;
        auto s = std::make_unique<Submission>();
        VkCommandPoolCreateInfo pi{VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO};
        pi.flags            = VK_COMMAND_POOL_CREATE_TRANSIENT_BIT;
        pi.queueFamilyIndex = queue_family_;
        VkFenceCreateInfo fi{VK_STRUCTURE_TYPE_FENCE_CREATE_INFO};
        VkCommandBuffer cmds[2]{};
        bool ok = vk.vkCreateCommandPool(core_.device, &pi, nullptr, &s->pool) == VK_SUCCESS &&
                  vk.vkCreateFence(core_.device, &fi, nullptr, &s->fence) == VK_SUCCESS;
        if (ok) {
            VkCommandBufferAllocateInfo ai{VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO};
            ai.commandPool        = s->pool;
            ai.level              = VK_COMMAND_BUFFER_LEVEL_PRIMARY;
            ai.commandBufferCount = 2;
            ok = vk.vkAllocateCommandBuffers(core_.device, &ai, cmds) == VK_SUCCESS;
        }
        if (ok && timestamp_bits_ != 0) {
            VkQueryPoolCreateInfo qi{VK_STRUCTURE_TYPE_QUERY_POOL_CREATE_INFO};
            qi.queryType  = VK_QUERY_TYPE_TIMESTAMP;
            qi.queryCount = 2;
            vk.vkCreateQueryPool(core_.device, &qi, nullptr, &s->timestamps);
        }
        if (!ok) { destroySubmission(*s); return nullptr; }
        s->init_cmd = cmds[0];
        s->cmd      = cmds[1];
        return s;
    }

    void destroySubmission(Submission& s) {
        auto& vk = core_.vk;
        s.refs.clear();
        s.arena.clear();
        for (VkDescriptorPool p : s.set_pools) vk.vkDestroyDescriptorPool(core_.device, p, nullptr);
        s.set_pools.clear();
        if (s.timestamps) vk.vkDestroyQueryPool(core_.device, s.timestamps, nullptr);
        if (s.fence)      vk.vkDestroyFence(core_.device, s.fence, nullptr);
        if (s.pool)       vk.vkDestroyCommandPool(core_.device, s.pool, nullptr);
        s.timestamps = VK_NULL_HANDLE;
        s.fence      = VK_NULL_HANDLE;
        s.pool       = VK_NULL_HANDLE;
    }

    /// Returns a finished (or never submitted) submission to the free list.
    void recycleLocked(std::unique_ptr<Submission> s) {
        s->refs.clear();
        for (size_t i = 0; i < s->set_pools.size() && i <= s->set_pool_index; ++i) {
            core_.vk.vkResetDescriptorPool(core_.device, s->set_pools[i], 0);
        }
        s->set_pool_index = 0;
        s->arena_index    = 0;
        s->arena_offset   = 0;
        core_.vk.vkResetCommandPool(core_.device, s->pool, 0);
        core_.vk.vkResetFences(core_.device, 1, &s->fence);
        free_.push_back(std::move(s));
    }

    void reclaimLocked() {
        for (auto it = in_flight_.begin(); it != in_flight_.end();) {
            if (core_.vk.vkGetFenceStatus(core_.device, (*it)->fence) != VK_SUCCESS) { ++it; continue; }
            auto done = std::move(*it);
            it = in_flight_.erase(it);
            recycleLocked(std::move(done));
        }
    }

    std::unique_ptr<Submission> acquire() {
        {
            std::lock_guard<std::mutex> lk(submit_mtx_);
            reclaimLocked();
            if (in_flight_.size() >= kMaxInFlight) {
                core_.vk.vkWaitForFences(core_.device, 1, &in_flight_.front()->fence, VK_TRUE, UINT64_MAX);
                reclaimLocked();
            }
            if (!free_.empty()) {
                auto s = std::move(free_.back());
                free_.pop_back();
                return s;
            }
        }
        return createSubmission();
    }

    /// New images: out of the undefined layout and cleared, before anything in this submission runs.
    void recordClears(VkCommandBuffer cmd, const std::vector<std::shared_ptr<VulkanTexture>>& fresh) {
        std::vector<VkImageMemoryBarrier> barriers;
        for (const auto& tex : fresh) {
            VkImageMemoryBarrier b{VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER};
            b.dstAccessMask       = VK_ACCESS_TRANSFER_WRITE_BIT;
            b.oldLayout           = VK_IMAGE_LAYOUT_UNDEFINED;
            b.newLayout           = VK_IMAGE_LAYOUT_GENERAL;
            b.srcQueueFamilyIndex = b.dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
            b.image               = tex->image;
            b.subresourceRange    = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1};
            barriers.push_back(b);
        }
        core_.vk.vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, VK_PIPELINE_STAGE_TRANSFER_BIT, 0,
                                      0, nullptr, 0, nullptr, static_cast<uint32_t>(barriers.size()), barriers.data());
        const VkClearColorValue zero{};
        const VkImageSubresourceRange range{VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1};
        for (const auto& tex : fresh) {
            core_.vk.vkCmdClearColorImage(cmd, tex->image, VK_IMAGE_LAYOUT_GENERAL, &zero, 1, &range);
        }
    }

    template <class Record>
    bool submit(bool wait, DispatchStats* stats, const Record& record) {
        if (!core_.device || lost_) return false;
        auto& vk = core_.vk;
        const auto t0 = std::chrono::steady_clock::now();
        auto s = acquire();
        if (!s) { recordError("Could not start a GPU submission"); return false; }

        VkCommandBufferBeginInfo bi{VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO};
        bi.flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT;
        bool recorded = vk.vkBeginCommandBuffer(s->cmd, &bi) == VK_SUCCESS;
        if (recorded) {
            if (s->timestamps) {
                vk.vkCmdResetQueryPool(s->cmd, s->timestamps, 0, 2);
                vk.vkCmdWriteTimestamp(s->cmd, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, s->timestamps, 0);
            }
            // Earlier submissions may still be running and this one may read what they write.
            VkMemoryBarrier before{VK_STRUCTURE_TYPE_MEMORY_BARRIER};
            before.srcAccessMask = VK_ACCESS_MEMORY_WRITE_BIT;
            before.dstAccessMask = VK_ACCESS_MEMORY_READ_BIT | VK_ACCESS_MEMORY_WRITE_BIT;
            vk.vkCmdPipelineBarrier(s->cmd, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, 0,
                                    1, &before, 0, nullptr, 0, nullptr);
            VulkanCommandEncoder enc(*this, *s);
            record(enc);
            VkMemoryBarrier after{VK_STRUCTURE_TYPE_MEMORY_BARRIER};
            after.srcAccessMask = VK_ACCESS_MEMORY_WRITE_BIT;
            after.dstAccessMask = VK_ACCESS_HOST_READ_BIT;
            vk.vkCmdPipelineBarrier(s->cmd, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, VK_PIPELINE_STAGE_HOST_BIT, 0,
                                    1, &after, 0, nullptr, 0, nullptr);
            if (s->timestamps) vk.vkCmdWriteTimestamp(s->cmd, VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT, s->timestamps, 1);
            recorded = vk.vkEndCommandBuffer(s->cmd) == VK_SUCCESS && !enc.hadError();
        }
        if (!recorded) {
            recordError("Submission dropped: a pass used an invalid resource or pipeline");
            std::lock_guard<std::mutex> lk(submit_mtx_);
            recycleLocked(std::move(s));
            return false;
        }

        VkResult r = VK_SUCCESS;
        Submission* running = s.get();
        {
            std::lock_guard<std::mutex> lk(submit_mtx_);
            std::vector<std::shared_ptr<VulkanTexture>> fresh;
            { std::lock_guard<std::mutex> tlk(mtx_); fresh.swap(pending_clears_); }
            VkCommandBuffer cmds[2];
            uint32_t count = 0;
            if (!fresh.empty() && vk.vkBeginCommandBuffer(s->init_cmd, &bi) == VK_SUCCESS) {
                recordClears(s->init_cmd, fresh);
                vk.vkEndCommandBuffer(s->init_cmd);
                cmds[count++] = s->init_cmd;
                for (auto& tex : fresh) s->refs.push_back(std::move(tex));
            }
            cmds[count++] = s->cmd;
            VkSubmitInfo si{VK_STRUCTURE_TYPE_SUBMIT_INFO};
            si.commandBufferCount = count;
            si.pCommandBuffers    = cmds;
            r = vk.vkQueueSubmit(queue_, 1, &si, s->fence);
            if (r == VK_SUCCESS && !wait) in_flight_.push_back(std::move(s));
        }
        const auto t1 = std::chrono::steady_clock::now();
        if (stats) {
            stats->cpu_submit_ms = std::chrono::duration<double, std::milli>(t1 - t0).count();
            stats->gpu_ms = 0.0;
        }
        if (r == VK_SUCCESS && !wait) return true;
        if (r == VK_SUCCESS) r = vk.vkWaitForFences(core_.device, 1, &running->fence, VK_TRUE, UINT64_MAX);
        if (r != VK_SUCCESS) {
            // Nothing here can be trusted again, so the submission is kept rather than recycled.
            lost_ = true;
            recordError("The GPU stopped responding (VkResult " + std::to_string(r) + ")");
            std::lock_guard<std::mutex> lk(submit_mtx_);
            in_flight_.push_back(std::move(s));
            return false;
        }
        if (stats && s->timestamps) {
            uint64_t ticks[2]{};
            if (vk.vkGetQueryPoolResults(core_.device, s->timestamps, 0, 2, sizeof(ticks), ticks, sizeof(uint64_t),
                                         VK_QUERY_RESULT_64_BIT) == VK_SUCCESS) {
                const uint64_t mask = timestamp_bits_ >= 64 ? ~0ull : ((1ull << timestamp_bits_) - 1ull);
                stats->gpu_ms = static_cast<double>((ticks[1] - ticks[0]) & mask) * props_.limits.timestampPeriod * 1e-6;
            }
        }
        std::lock_guard<std::mutex> lk(submit_mtx_);
        recycleLocked(std::move(s));
        return true;
    }

    DeviceCore                       core_{}; // first: every object below refers to it
    std::string                      shader_dir_;
    VkInstance                       instance_  = VK_NULL_HANDLE;
    VkDebugUtilsMessengerEXT         messenger_ = VK_NULL_HANDLE;
    VkPhysicalDevice                 physical_  = VK_NULL_HANDLE;
    VkPhysicalDeviceProperties       props_{};
    VkPhysicalDeviceMemoryProperties memory_{};
    uint32_t                         queue_family_   = 0;
    uint32_t                         timestamp_bits_ = 0;
    VkQueue                          queue_ = VK_NULL_HANDLE;
    VkPipelineCache                  cache_ = VK_NULL_HANDLE;
    bool                             cache_control_ = false;
    std::atomic<bool>                lost_{false};

    // Lock order: staging_mtx_, submit_mtx_, mtx_. The error and render pass locks are leaves.
    mutable std::mutex mtx_, error_mtx_;
    std::mutex         submit_mtx_, staging_mtx_, pass_mtx_;
    std::string        last_error_;
    uint64_t           next_id_ = 0;
    uint64_t           allocated_tex_bytes_ = 0, allocated_buf_bytes_ = 0, peak_tex_bytes_ = 0;

    std::unordered_map<uint64_t, std::shared_ptr<VulkanTexture>>    textures_;
    std::unordered_map<uint64_t, std::shared_ptr<VulkanBuffer>>     buffers_;
    std::unordered_map<uint64_t, std::shared_ptr<VulkanSampler>>    samplers_;
    std::unordered_map<uint64_t, std::shared_ptr<VulkanPipeline>>   compute_pipelines_, render_pipelines_;
    std::unordered_map<std::string, std::shared_ptr<VulkanShader>>  shaders_;
    std::unordered_map<uint32_t, VkRenderPass>                      render_passes_;
    std::vector<std::shared_ptr<VulkanTexture>>                     pending_clears_;
    std::shared_ptr<VulkanBuffer>                                   upload_staging_, readback_staging_;

    bool                                     batching_ = false;
    std::vector<std::function<bool()>>       batch_;
    std::vector<std::unique_ptr<Submission>> free_;
    std::deque<std::unique_ptr<Submission>>  in_flight_;
};

// ── Encoder ─────────────────────────────────────────────────────────────────────────────────────

void VulkanCommandEncoder::fail(const std::string& why) {
    if (!had_error_) dev_.recordError(why);
    had_error_ = true;
}

void VulkanCommandEncoder::synchronize(const std::vector<Touch>& touches) {
    const auto in = [](const std::vector<const GpuObject*>& v, const GpuObject* o) {
        return std::find(v.begin(), v.end(), o) != v.end();
    };
    const bool collides = std::any_of(touches.begin(), touches.end(), [&](const Touch& t) {
        return in(written_, t.object) || (t.write && in(read_, t.object));
    });
    if (collides) {
        constexpr VkPipelineStageFlags kStages = VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT | VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT |
                                                 VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT | VK_PIPELINE_STAGE_TRANSFER_BIT;
        VkMemoryBarrier b{VK_STRUCTURE_TYPE_MEMORY_BARRIER};
        b.srcAccessMask = VK_ACCESS_MEMORY_WRITE_BIT;
        b.dstAccessMask = VK_ACCESS_MEMORY_READ_BIT | VK_ACCESS_MEMORY_WRITE_BIT;
        dev_.vk().vkCmdPipelineBarrier(sub_.cmd, kStages, kStages, 0, 1, &b, 0, nullptr, 0, nullptr);
        read_.clear();
        written_.clear();
    }
    for (const Touch& t : touches) (t.write ? written_ : read_).push_back(t.object);
}

VkDescriptorSet VulkanCommandEncoder::bind(const VulkanPipeline& pipeline, const BindGroup& group, std::vector<Touch>& touches) {
    VkDescriptorSet set = dev_.allocateSet(sub_, pipeline.set_layout);
    if (!set) { fail("Out of descriptor sets for `" + pipeline.name + "`"); return VK_NULL_HANDLE; }

    const size_t B = group.buffers.size(), T = group.textures.size(), S = group.samplers.size();
    std::vector<VkDescriptorBufferInfo> buffers;
    std::vector<VkDescriptorImageInfo>  images;
    buffers.reserve(pipeline.bindings.size()); // the writes point into these
    images.reserve(pipeline.bindings.size());
    std::vector<VkWriteDescriptorSet> writes;

    for (const ShaderBinding& b : pipeline.bindings) {
        const auto wrong = [&](const char* what) {
            fail("`" + pipeline.name + "` binding " + std::to_string(b.binding) + ": " + what);
            return VkDescriptorSet{VK_NULL_HANDLE};
        };
        VkWriteDescriptorSet w{VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET};
        w.dstSet          = set;
        w.dstBinding      = b.binding;
        w.descriptorCount = 1;
        w.descriptorType  = b.type;
        if (isBufferType(b.type)) {
            if (b.binding >= B) return wrong("no buffer was given");
            const BufferBinding& bb = group.buffers[b.binding];
            VkDescriptorBufferInfo info{};
            if (bb.inline_data && bb.inline_size > 0) {
                if (bb.inline_size > 4096u || !dev_.snapshot(sub_, bb.inline_data, bb.inline_size, info)) return wrong("inline constants are too large");
            } else {
                auto buf = dev_.lookupBuffer(bb.buffer);
                if (!buf || bb.offset >= buf->desc.size_bytes) return wrong("the buffer does not exist");
                // Small uniform buffers are read when the pass is recorded, so a caller may rewrite one
                // between two passes of a submission, as Metal's setBytes allows.
                const bool constants = hasUsage(buf->desc.usage, BufferUsage::Uniform) &&
                                       !hasUsage(buf->desc.usage, BufferUsage::Storage) &&
                                       bb.offset == 0 && buf->desc.size_bytes <= 4096u;
                if (constants) {
                    if (!dev_.snapshot(sub_, buf->mapped, static_cast<uint32_t>(buf->desc.size_bytes), info)) return wrong("out of memory");
                } else {
                    const VkDeviceSize align = b.type == VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER
                        ? dev_.limits().minUniformBufferOffsetAlignment : dev_.limits().minStorageBufferOffsetAlignment;
                    if (align && bb.offset % align != 0) return wrong("the buffer offset is not aligned");
                    VkDeviceSize range = buf->desc.size_bytes - bb.offset;
                    if (b.type == VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER) range = std::min<VkDeviceSize>(range, dev_.limits().maxUniformBufferRange);
                    else if (range > dev_.limits().maxStorageBufferRange) return wrong("the buffer is larger than this GPU can bind");
                    info = {buf->buffer, bb.offset, range};
                    keep(buf);
                    touches.push_back({buf.get(), b.writes});
                }
            }
            buffers.push_back(info);
            w.pBufferInfo = &buffers.back();
        } else if (b.type == VK_DESCRIPTOR_TYPE_SAMPLER) {
            if (b.binding < B + T || b.binding >= B + T + S) return wrong("no sampler was given");
            auto sampler = dev_.lookupSampler(group.samplers[b.binding - B - T].sampler);
            if (!sampler) return wrong("the sampler does not exist");
            keep(sampler);
            images.push_back({sampler->sampler, VK_NULL_HANDLE, VK_IMAGE_LAYOUT_UNDEFINED});
            w.pImageInfo = &images.back();
        } else {
            if (b.binding < B || b.binding >= B + T) return wrong("no texture was given");
            auto tex = dev_.lookupTexture(group.textures[b.binding - B].texture);
            if (!tex) return wrong("the texture does not exist");
            const TextureUsage need = b.type == VK_DESCRIPTOR_TYPE_STORAGE_IMAGE ? TextureUsage::Storage : TextureUsage::Sampled;
            if (!hasUsage(tex->desc.usage, need)) return wrong("the texture was not created for this use");
            keep(tex);
            touches.push_back({tex.get(), b.writes});
            images.push_back({VK_NULL_HANDLE, tex->view, VK_IMAGE_LAYOUT_GENERAL});
            w.pImageInfo = &images.back();
        }
        writes.push_back(w);
    }
    dev_.vk().vkUpdateDescriptorSets(dev_.device(), static_cast<uint32_t>(writes.size()), writes.data(), 0, nullptr);
    return set;
}

void VulkanCommandEncoder::dispatchCompute(GpuComputePipelineHandle handle, const BindGroup& bindings,
                                           uint32_t grid_w, uint32_t grid_h, uint32_t grid_d,
                                           uint32_t tg_w, uint32_t tg_h, uint32_t tg_d) {
    auto pipeline = dev_.lookupCompute(handle);
    if (!pipeline || !grid_w || !grid_h || !grid_d || !tg_w || !tg_h || !tg_d) { fail("Dispatch without a pipeline or with an empty grid"); return; }
    std::vector<Touch> touches;
    VkDescriptorSet set = bind(*pipeline, bindings, touches);
    if (!set) return;
    keep(pipeline);
    synchronize(touches);
    const auto& vk = dev_.vk();
    vk.vkCmdBindPipeline(sub_.cmd, VK_PIPELINE_BIND_POINT_COMPUTE, pipeline->pipeline);
    vk.vkCmdBindDescriptorSets(sub_.cmd, VK_PIPELINE_BIND_POINT_COMPUTE, pipeline->layout, 0, 1, &set, 0, nullptr);
    vk.vkCmdDispatch(sub_.cmd, (grid_w + tg_w - 1u) / tg_w, (grid_h + tg_h - 1u) / tg_h, (grid_d + tg_d - 1u) / tg_d);
}

void VulkanCommandEncoder::draw(GpuRenderPipelineHandle handle, GpuTextureHandle color_target, const BindGroup& bindings,
                                bool whole, uint32_t x, uint32_t y, uint32_t w, uint32_t h) {
    auto pipeline = dev_.lookupRender(handle);
    auto target   = dev_.lookupTexture(color_target);
    if (!pipeline || !target || !target->framebuffer) { fail("Draw without a pipeline or render target"); return; }
    if (whole) { w = target->desc.width; h = target->desc.height; }
    if (w == 0 || h == 0 || x >= target->desc.width || y >= target->desc.height ||
        w > target->desc.width - x || h > target->desc.height - y) { fail("Draw outside its target"); return; }
    if (pipeline->target_format != target->desc.format) { fail("`" + pipeline->name + "` was built for another target format"); return; }
    std::vector<Touch> touches;
    VkDescriptorSet set = bind(*pipeline, bindings, touches);
    if (!set) return;
    keep(pipeline);
    keep(target);
    touches.push_back({target.get(), true});
    synchronize(touches);

    const auto& vk = dev_.vk();
    VkRenderPassBeginInfo bi{VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO};
    bi.renderPass  = dev_.renderPass(target->desc.format, !whole);
    bi.framebuffer = target->framebuffer;
    bi.renderArea  = {{static_cast<int32_t>(x), static_cast<int32_t>(y)}, {w, h}};
    vk.vkCmdBeginRenderPass(sub_.cmd, &bi, VK_SUBPASS_CONTENTS_INLINE);
    // Clip space points down in Vulkan and up in Metal; a negative height turns it over.
    const VkViewport viewport{static_cast<float>(x), static_cast<float>(y) + static_cast<float>(h),
                              static_cast<float>(w), -static_cast<float>(h), 0.0f, 1.0f};
    vk.vkCmdSetViewport(sub_.cmd, 0, 1, &viewport);
    vk.vkCmdSetScissor(sub_.cmd, 0, 1, &bi.renderArea);
    vk.vkCmdBindPipeline(sub_.cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, pipeline->pipeline);
    vk.vkCmdBindDescriptorSets(sub_.cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, pipeline->layout, 0, 1, &set, 0, nullptr);
    vk.vkCmdDraw(sub_.cmd, 3, 1, 0, 0);
    vk.vkCmdEndRenderPass(sub_.cmd);
}

void VulkanCommandEncoder::drawFullscreenFragment(GpuRenderPipelineHandle pipeline, GpuTextureHandle color_target,
                                                  const BindGroup& bindings) {
    draw(pipeline, color_target, bindings, true, 0, 0, 0, 0);
}

void VulkanCommandEncoder::drawSubrectFragment(GpuRenderPipelineHandle pipeline, GpuTextureHandle color_target,
                                               uint32_t dst_x, uint32_t dst_y, uint32_t dst_w, uint32_t dst_h,
                                               const BindGroup& bindings) {
    draw(pipeline, color_target, bindings, false, dst_x, dst_y, dst_w, dst_h);
}

void VulkanCommandEncoder::copyTexture2DRegion(GpuTextureHandle src_tex, uint32_t src_x, uint32_t src_y,
                                               GpuTextureHandle dst_tex, uint32_t dst_x, uint32_t dst_y,
                                               uint32_t width, uint32_t height) {
    auto src = dev_.lookupTexture(src_tex);
    auto dst = dev_.lookupTexture(dst_tex);
    const auto inside = [&](const TextureDesc& d, uint32_t x, uint32_t y) {
        return x < d.width && y < d.height && width <= d.width - x && height <= d.height - y;
    };
    if (!src || !dst || !width || !height || src->desc.format != dst->desc.format ||
        !inside(src->desc, src_x, src_y) || !inside(dst->desc, dst_x, dst_y)) { fail("Texture copy outside its textures"); return; }
    keep(src);
    keep(dst);
    synchronize({{src.get(), false}, {dst.get(), true}});
    VkImageCopy c{};
    c.srcSubresource = c.dstSubresource = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1};
    c.srcOffset = {static_cast<int32_t>(src_x), static_cast<int32_t>(src_y), 0};
    c.dstOffset = {static_cast<int32_t>(dst_x), static_cast<int32_t>(dst_y), 0};
    c.extent    = {width, height, 1};
    dev_.vk().vkCmdCopyImage(sub_.cmd, src->image, VK_IMAGE_LAYOUT_GENERAL, dst->image, VK_IMAGE_LAYOUT_GENERAL, 1, &c);
}

void VulkanCommandEncoder::copyBufferToImage(const std::shared_ptr<VulkanBuffer>& src, uint64_t src_offset,
                                             uint32_t bytes_per_row, uint32_t rows_per_image,
                                             const std::shared_ptr<VulkanTexture>& dst,
                                             uint32_t y, uint32_t width, uint32_t height, uint32_t depth) {
    const uint32_t bpp = dst ? bytesPerPixel(dst->desc.format) : 0u;
    if (!src || !dst || !bpp || !width || !height || !depth || bytes_per_row % bpp != 0 || src_offset % 4u != 0 ||
        bytes_per_row / bpp < width || rows_per_image < height) { fail("Buffer copy with an invalid layout"); return; }
    keep(src);
    keep(dst);
    synchronize({{src.get(), false}, {dst.get(), true}});
    VkBufferImageCopy c{};
    c.bufferOffset      = src_offset;
    c.bufferRowLength   = bytes_per_row / bpp;
    c.bufferImageHeight = rows_per_image;
    c.imageSubresource  = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1};
    c.imageOffset       = {0, static_cast<int32_t>(y), 0};
    c.imageExtent       = {width, height, depth};
    dev_.vk().vkCmdCopyBufferToImage(sub_.cmd, src->buffer, dst->image, VK_IMAGE_LAYOUT_GENERAL, 1, &c);
}

void VulkanCommandEncoder::copyBufferToTexture2D(GpuBufferHandle src_buffer, uint64_t src_offset, uint32_t bytes_per_row,
                                                 GpuTextureHandle dst_tex, uint32_t width, uint32_t height) {
    copyBufferToImage(dev_.lookupBuffer(src_buffer), src_offset, bytes_per_row, height,
                      dev_.lookupTexture(dst_tex), 0, width, height, 1);
}

void VulkanCommandEncoder::copyBufferToTexture3D(GpuBufferHandle src_buffer, uint64_t src_offset, uint32_t bytes_per_row,
                                                 uint32_t bytes_per_image, GpuTextureHandle dst_tex,
                                                 uint32_t width, uint32_t height, uint32_t depth) {
    if (!bytes_per_row || bytes_per_image % bytes_per_row != 0) { fail("Buffer copy with an invalid layout"); return; }
    copyBufferToImage(dev_.lookupBuffer(src_buffer), src_offset, bytes_per_row, bytes_per_image / bytes_per_row,
                      dev_.lookupTexture(dst_tex), 0, width, height, depth);
}

void VulkanCommandEncoder::copyBufferToRows(const std::shared_ptr<VulkanBuffer>& src, uint32_t row_texels,
                                            const std::shared_ptr<VulkanTexture>& dst, uint32_t y, uint32_t rows) {
    copyBufferToImage(src, 0, row_texels * bytesPerPixel(dst->desc.format), rows, dst, y, dst->desc.width, rows, 1);
}

void VulkanCommandEncoder::copyRowsToBuffer(const std::shared_ptr<VulkanTexture>& src, uint32_t y, uint32_t rows,
                                            const std::shared_ptr<VulkanBuffer>& dst, uint32_t row_texels) {
    keep(src);
    keep(dst);
    synchronize({{src.get(), false}, {dst.get(), true}});
    VkBufferImageCopy c{};
    c.bufferRowLength   = row_texels;
    c.bufferImageHeight = rows;
    c.imageSubresource  = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1};
    c.imageOffset       = {0, static_cast<int32_t>(y), 0};
    c.imageExtent       = {src->desc.width, rows, 1};
    dev_.vk().vkCmdCopyImageToBuffer(sub_.cmd, src->image, VK_IMAGE_LAYOUT_GENERAL, dst->buffer, 1, &c);
}

void VulkanCommandEncoder::clearBuffer(GpuBufferHandle handle, uint64_t offset, uint64_t size_bytes) {
    auto buf = dev_.lookupBuffer(handle);
    if (!buf || offset % 4u != 0 || size_bytes % 4u != 0 || offset > buf->desc.size_bytes ||
        size_bytes > buf->desc.size_bytes - offset) { fail("Buffer clear outside its buffer"); return; }
    if (size_bytes == 0) return;
    keep(buf);
    synchronize({{buf.get(), true}});
    dev_.vk().vkCmdFillBuffer(sub_.cmd, buf->buffer, offset, size_bytes, 0u);
}

} // namespace

std::unique_ptr<IGpuDevice> createVulkanDevice(const std::string& compiled_shader_dir, std::string* out_error) {
    auto dev = std::make_unique<VulkanDevice>(compiled_shader_dir);
    if (dev->open()) return dev;
    if (out_error) *out_error = dev->lastError();
    return nullptr;
}

} // namespace film::compute

#endif // FILM_ENABLE_VULKAN
