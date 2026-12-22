#include "film/compute/backend.hpp"

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <TargetConditionals.h>
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstring>
#include <iostream>
#include <mutex>
#include <unordered_map>
#include <vector>

namespace film::compute {

namespace {

MTLPixelFormat toMetalFormat(PixelFormat fmt) noexcept {
    switch (fmt) {
        case PixelFormat::RGBA16Uint:   return MTLPixelFormatRGBA16Uint;
        case PixelFormat::R32Float:     return MTLPixelFormatR32Float;
        case PixelFormat::RGBA16Float:  return MTLPixelFormatRGBA16Float;
        case PixelFormat::RGBA32Float:  return MTLPixelFormatRGBA32Float;
        case PixelFormat::RGBA8Unorm:   return MTLPixelFormatRGBA8Unorm;
        case PixelFormat::BGRA8Unorm:   return MTLPixelFormatBGRA8Unorm;
        case PixelFormat::RGB10A2Unorm: return MTLPixelFormatRGB10A2Unorm;
        case PixelFormat::RGBA16Unorm:  return MTLPixelFormatRGBA16Unorm;
        case PixelFormat::R8Unorm:      return MTLPixelFormatR8Unorm;
        case PixelFormat::RG8Unorm:     return MTLPixelFormatRG8Unorm;
        case PixelFormat::R16Unorm:     return MTLPixelFormatR16Unorm;
        case PixelFormat::RG16Unorm:    return MTLPixelFormatRG16Unorm;
        case PixelFormat::RGB9E5Float:  return MTLPixelFormatRGB9E5Float;
        case PixelFormat::RGBA8Srgb:    return MTLPixelFormatRGBA8Unorm_sRGB;
    }
    return MTLPixelFormatRGBA16Float;
}

MTLTextureUsage toMetalUsage(TextureUsage u) noexcept {
    MTLTextureUsage mu = 0;
    if (hasUsage(u, TextureUsage::Sampled))      mu |= MTLTextureUsageShaderRead;
    if (hasUsage(u, TextureUsage::Storage))      mu |= MTLTextureUsageShaderWrite;
    if (hasUsage(u, TextureUsage::RenderTarget)) mu |= MTLTextureUsageRenderTarget;
    return mu;
}

TextureUsage fromMetalUsage(MTLTextureUsage mu) noexcept {
    TextureUsage u = TextureUsage::CopySrc | TextureUsage::CopyDst;
    if (mu & MTLTextureUsageShaderRead)   u = u | TextureUsage::Sampled;
    if (mu & MTLTextureUsageShaderWrite)  u = u | TextureUsage::Storage;
    if (mu & MTLTextureUsageRenderTarget) u = u | TextureUsage::RenderTarget;
    return u;
}

struct MetalTextureRecord {
    id<MTLTexture> tex = nil;
    TextureDesc    desc{};
    bool           external = false;
};

struct MetalBufferRecord {
    id<MTLBuffer> buf = nil;
    BufferDesc    desc{};
};

class MetalDevice;

class MetalCommandEncoder final : public IGpuCommandEncoder {
public:
    MetalCommandEncoder(MetalDevice& dev, id<MTLCommandBuffer> cmd)
        : dev_(dev), cmd_(cmd) {}
    ~MetalCommandEncoder() override { endActiveComputeEncoder(); }

    void endActiveComputeEncoder() {
        if (active_compute_enc_) {
            [active_compute_enc_ endEncoding];
            active_compute_enc_ = nil;
        }
    }

    void dispatchCompute(GpuComputePipelineHandle pipeline,
                         const BindGroup& bindings,
                         uint32_t grid_w,
                         uint32_t grid_h,
                         uint32_t grid_d,
                         uint32_t tg_w,
                         uint32_t tg_h,
                         uint32_t tg_d) override;

    void drawFullscreenFragment(GpuRenderPipelineHandle pipeline,
                                GpuTextureHandle color_target,
                                const BindGroup& bindings) override;

    void drawSubrectFragment(GpuRenderPipelineHandle pipeline,
                             GpuTextureHandle color_target,
                             uint32_t dst_x,
                             uint32_t dst_y,
                             uint32_t dst_w,
                             uint32_t dst_h,
                             const BindGroup& bindings) override;

    void copyTexture2DRegion(GpuTextureHandle src_tex,
                             uint32_t src_x,
                             uint32_t src_y,
                             GpuTextureHandle dst_tex,
                             uint32_t dst_x,
                             uint32_t dst_y,
                             uint32_t width,
                             uint32_t height) override;

    void copyBufferToTexture2D(GpuBufferHandle src_buffer,
                               uint64_t src_offset,
                               uint32_t bytes_per_row,
                               GpuTextureHandle dst_tex,
                               uint32_t width,
                               uint32_t height) override;

    void copyBufferToTexture3D(GpuBufferHandle src_buffer,
                               uint64_t src_offset,
                               uint32_t bytes_per_row,
                               uint32_t bytes_per_image,
                               GpuTextureHandle dst_tex,
                               uint32_t width,
                               uint32_t height,
                               uint32_t depth) override;

    void clearBuffer(GpuBufferHandle buffer, uint64_t offset, uint64_t size_bytes) override;

    bool ofxMetalBufferToTexture(void* src_mtl_buffer, uint32_t row_stride_bytes, bool flip_y,
                                 uint32_t transfer_mode, const float* mat3x3,
                                 GpuTextureHandle dst_tex, uint32_t flags = 0u) override;
    bool ofxTextureToMetalBuffer(GpuTextureHandle src_tex, void* dst_mtl_buffer,
                                 uint32_t row_stride_bytes, bool flip_y,
                                 uint32_t transfer_mode, const float* mat3x3,
                                 GpuTextureHandle alpha_src_tex = {}, uint32_t flags = 0u) override;

    bool hadError() const noexcept { return had_error_; }

private:
    MetalDevice&                  dev_;
    id<MTLCommandBuffer>          cmd_ = nil;
    id<MTLComputeCommandEncoder>  active_compute_enc_ = nil;
    bool                          had_error_ = false;
};

class MetalDevice final : public IGpuDevice {
public:
    explicit MetalDevice(const std::string& shader_dir,
                         void* external_mtl_device = nullptr,
                         void* external_mtl_queue = nullptr)
        : shader_dir_(shader_dir)
    {
        @autoreleasepool {
            device_ = external_mtl_device ? (__bridge id<MTLDevice>)external_mtl_device
                                          : MTLCreateSystemDefaultDevice();
            if (device_) {
                queue_ = external_mtl_queue ? (__bridge id<MTLCommandQueue>)external_mtl_queue
                                            : [device_ newCommandQueue];
                MTLBinaryArchiveDescriptor* ad = [MTLBinaryArchiveDescriptor new];
                NSError* err = nil;
                archive_ = [device_ newBinaryArchiveWithDescriptor:ad error:&err];
            }
        }
    }

    ~MetalDevice() override {
        @autoreleasepool {
            textures_.clear();
            buffers_.clear();
            compute_pipelines_.clear();
            render_pipelines_.clear();
            samplers_.clear();
            libraries_.clear();
            ofx_in_pso_ = nil;
            ofx_out_pso_ = nil;
            staging_buf_ = nil;
            unarchived_.clear();
            archive_ = nil;
            queue_ = nil;
            device_ = nil;
        }
    }

    bool valid() const noexcept { return device_ != nil && queue_ != nil; }

    GpuBackendKind backendKind() const noexcept override { return GpuBackendKind::Metal; }

    std::string deviceName() const override {
        @autoreleasepool {
            return device_ ? std::string([[device_ name] UTF8String]) : std::string("Unavailable");
        }
    }

    GpuTextureHandle createTexture(const TextureDesc& desc) override {
        @autoreleasepool {
            if (!device_ || desc.width == 0 || desc.height == 0 || desc.depth == 0) return {};
            if (desc.dim == TextureDim::Tex3D) {
                if (desc.width > 2048u || desc.height > 2048u || desc.depth > 2048u) return {};
            } else {
                if (desc.width > 16384u || desc.height > 16384u || desc.depth > 1u) return {};
            }
            MTLTextureDescriptor* td = [MTLTextureDescriptor new];
            td.textureType = (desc.dim == TextureDim::Tex3D) ? MTLTextureType3D : MTLTextureType2D;
            td.pixelFormat = toMetalFormat(desc.format);
            td.width       = desc.width;
            td.height      = desc.height;
            td.depth       = (desc.dim == TextureDim::Tex3D) ? desc.depth : 1;
            td.mipmapLevelCount = 1;
            td.usage       = toMetalUsage(desc.usage);
            td.storageMode = (hasUsage(desc.usage, TextureUsage::HostVisible) && [device_ hasUnifiedMemory])
                ? MTLStorageModeShared
                : MTLStorageModePrivate;

            id<MTLTexture> tex = [device_ newTextureWithDescriptor:td];
            if (!tex) return {};
            if (desc.debug_label) tex.label = [NSString stringWithUTF8String:desc.debug_label];

            uint64_t id = 0;
            {
                std::lock_guard<std::mutex> lk(mtx_);
                id = ++next_id_;
                textures_[id] = {tex, desc, false};
                allocated_tex_bytes_ += desc.byteSize();
                peak_tex_bytes_ = std::max(peak_tex_bytes_, allocated_tex_bytes_ + allocated_buf_bytes_);
            }
            return {id};
        }
    }

    void destroyTexture(GpuTextureHandle handle) override {
        @autoreleasepool {
            std::lock_guard<std::mutex> lk(mtx_);
            auto it = textures_.find(handle.id);
            if (it == textures_.end()) return;
            if (!it->second.external) {
                uint64_t sz = it->second.desc.byteSize();
                allocated_tex_bytes_ = (allocated_tex_bytes_ >= sz) ? (allocated_tex_bytes_ - sz) : 0;
            }
            textures_.erase(it);
        }
    }

    TextureDesc textureDesc(GpuTextureHandle handle) const noexcept override {
        std::lock_guard<std::mutex> lk(mtx_);
        auto it = textures_.find(handle.id);
        if (it != textures_.end()) return it->second.desc;
        TextureDesc invalid{};
        invalid.width = 0;
        invalid.height = 0;
        invalid.depth = 0;
        return invalid;
    }

    GpuTextureHandle wrapExternalTexture(void* native_handle, const TextureDesc& desc) override {
        @autoreleasepool {
            if (!native_handle || desc.width == 0 || desc.height == 0 || desc.depth == 0) return {};
            id<MTLTexture> tex = (__bridge id<MTLTexture>)native_handle;
            // Strictly validate descriptor against native MTLTexture dimensions, depth, mips, format, type, and usage!
            const uint32_t expectedDepth = (desc.dim == TextureDim::Tex3D) ? desc.depth : 1u;
            if (tex.width != desc.width || tex.height != desc.height ||
                tex.depth != expectedDepth || tex.mipmapLevelCount < 1 ||
                tex.pixelFormat != toMetalFormat(desc.format)) {
                return {};
            }
            if (tex.storageMode == MTLStorageModeMemoryless) {
                return {};
            }
            if ((desc.dim == TextureDim::Tex3D && tex.textureType != MTLTextureType3D) ||
                (desc.dim == TextureDim::Tex2D && tex.textureType != MTLTextureType2D)) {
                return {};
            }
            const TextureUsage actualUsage = fromMetalUsage(tex.usage);
            if (desc.usage != TextureUsage::None) {
                const uint32_t req = static_cast<uint32_t>(desc.usage);
                const uint32_t act = static_cast<uint32_t>(actualUsage);
                if ((act & req) != req) {
                    return {};
                }
            }
            TextureDesc recorded = desc;
            recorded.depth = expectedDepth;
            recorded.usage = actualUsage;
            uint64_t id = 0;
            {
                std::lock_guard<std::mutex> lk(mtx_);
                id = ++next_id_;
                textures_[id] = {tex, recorded, true};
            }
            return {id};
        }
    }

    GpuBufferHandle createBuffer(const BufferDesc& desc) override {
        @autoreleasepool {
            if (!device_ || desc.size_bytes == 0 || desc.size_bytes > (2ull * 1024 * 1024 * 1024)) return {};
            id<MTLBuffer> buf = [device_ newBufferWithLength:desc.size_bytes
                                                     options:MTLResourceStorageModeShared];
            if (!buf) return {};
            if (desc.debug_label) buf.label = [NSString stringWithUTF8String:desc.debug_label];
            uint64_t id = 0;
            {
                std::lock_guard<std::mutex> lk(mtx_);
                id = ++next_id_;
                buffers_[id] = {buf, desc};
                allocated_buf_bytes_ += desc.size_bytes;
                peak_tex_bytes_ = std::max(peak_tex_bytes_, allocated_tex_bytes_ + allocated_buf_bytes_);
            }
            return {id};
        }
    }

    void destroyBuffer(GpuBufferHandle handle) override {
        @autoreleasepool {
            std::lock_guard<std::mutex> lk(mtx_);
            auto it = buffers_.find(handle.id);
            if (it == buffers_.end()) return;
            uint64_t sz = it->second.desc.size_bytes;
            allocated_buf_bytes_ = (allocated_buf_bytes_ >= sz) ? (allocated_buf_bytes_ - sz) : 0;
            buffers_.erase(it);
        }
    }

    bool uploadBuffer(GpuBufferHandle handle, std::span<const uint8_t> data, uint64_t offset) override {
        id<MTLBuffer> buf = nil;
        uint64_t sz = 0;
        {
            std::lock_guard<std::mutex> lk(mtx_);
            auto it = buffers_.find(handle.id);
            if (it == buffers_.end() || !it->second.buf) return false;
            buf = it->second.buf;
            sz  = it->second.desc.size_bytes;
        }
        if (offset + data.size() > sz) return false;
        std::memcpy(static_cast<uint8_t*>([buf contents]) + offset, data.data(), data.size());
        return true;
    }

    bool readbackBuffer(GpuBufferHandle handle, std::span<uint8_t> dst, uint64_t offset) override {
        id<MTLBuffer> buf = nil;
        uint64_t sz = 0;
        {
            std::lock_guard<std::mutex> lk(mtx_);
            auto it = buffers_.find(handle.id);
            if (it == buffers_.end() || !it->second.buf) return false;
            buf = it->second.buf;
            sz  = it->second.desc.size_bytes;
        }
        if (offset + dst.size() > sz) return false;
        std::memcpy(dst.data(), static_cast<const uint8_t*>([buf contents]) + offset, dst.size());
        return true;
    }

    bool uploadTexture2D(GpuTextureHandle handle, std::span<const uint8_t> data, uint32_t bytes_per_row) override {
        @autoreleasepool {
            id<MTLTexture> tex = nil;
            TextureDesc d{};
            {
                std::lock_guard<std::mutex> lk(mtx_);
                auto it = textures_.find(handle.id);
                if (it == textures_.end() || !it->second.tex) return false;
                tex = it->second.tex;
                d   = it->second.desc;
            }
            uint32_t bpp = bytesPerPixel(d.format);
            uint32_t minRow = d.width * bpp;
            uint32_t maxRow = 16384u * bpp;
            uint32_t bpr = (bytes_per_row != 0) ? bytes_per_row : minRow;
            if (bpp == 0 || bpr < minRow || bpr > maxRow || (bpr % bpp) != 0) return false;
            if (static_cast<uint64_t>(bpr) * d.height > data.size()) return false;
            if (tex.storageMode == MTLStorageModeShared) {
                [tex replaceRegion:MTLRegionMake2D(0, 0, d.width, d.height)
                       mipmapLevel:0
                         withBytes:data.data()
                       bytesPerRow:bpr];
                return true;
            }
            // Private texture: stage via persistent reusable shared buffer guarded by staging_mtx_
            const NSUInteger needBytes = static_cast<NSUInteger>(bpr) * d.height;
            std::lock_guard<std::mutex> slk(staging_mtx_);
            id<MTLBuffer> stage = ensureStagingBufferLocked(needBytes);
            if (!stage) return false;
            std::memcpy([stage contents], data.data(), needBytes);
            id<MTLCommandBuffer> cb = [queue_ commandBuffer];
            id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
            [blit copyFromBuffer:stage
                    sourceOffset:0
               sourceBytesPerRow:bpr
             sourceBytesPerImage:needBytes
                      sourceSize:MTLSizeMake(d.width, d.height, 1)
                       toTexture:tex
                destinationSlice:0
                destinationLevel:0
               destinationOrigin:MTLOriginMake(0, 0, 0)];
            [blit endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            return cb.status == MTLCommandBufferStatusCompleted;
        }
    }

    bool readbackTexture2D(GpuTextureHandle handle, std::span<uint8_t> dst, uint32_t bytes_per_row) override {
        @autoreleasepool {
            id<MTLTexture> tex = nil;
            TextureDesc d{};
            {
                std::lock_guard<std::mutex> lk(mtx_);
                auto it = textures_.find(handle.id);
                if (it == textures_.end() || !it->second.tex) return false;
                tex = it->second.tex;
                d   = it->second.desc;
            }
            uint32_t bpp = bytesPerPixel(d.format);
            uint32_t minRow = d.width * bpp;
            uint32_t maxRow = 16384u * bpp;
            uint32_t bpr = (bytes_per_row != 0) ? bytes_per_row : minRow;
            if (bpp == 0 || bpr < minRow || bpr > maxRow || (bpr % bpp) != 0) return false;
            if (static_cast<uint64_t>(bpr) * d.height > dst.size()) return false;
            if (tex.storageMode == MTLStorageModeShared) {
                [tex getBytes:dst.data()
                  bytesPerRow:bpr
                   fromRegion:MTLRegionMake2D(0, 0, d.width, d.height)
                  mipmapLevel:0];
                return true;
            }
            const NSUInteger needBytes = static_cast<NSUInteger>(bpr) * d.height;
            std::lock_guard<std::mutex> slk(staging_mtx_);
            id<MTLBuffer> stage = ensureStagingBufferLocked(needBytes);
            if (!stage) return false;
            id<MTLCommandBuffer> cb = [queue_ commandBuffer];
            id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
            [blit copyFromTexture:tex
                      sourceSlice:0
                      sourceLevel:0
                     sourceOrigin:MTLOriginMake(0, 0, 0)
                       sourceSize:MTLSizeMake(d.width, d.height, 1)
                         toBuffer:stage
                destinationOffset:0
           destinationBytesPerRow:bpr
         destinationBytesPerImage:needBytes];
            [blit endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            if (cb.status != MTLCommandBufferStatusCompleted) return false;
            std::memcpy(dst.data(), [stage contents], needBytes);
            return true;
        }
    }

    GpuSamplerHandle createSampler(const SamplerDesc& desc) override {
        @autoreleasepool {
            if (!device_) return {};
            MTLSamplerDescriptor* sd = [MTLSamplerDescriptor new];
            sd.minFilter = desc.linear_filter ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
            sd.magFilter = desc.linear_filter ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
            sd.sAddressMode = desc.clamp_to_edge ? MTLSamplerAddressModeClampToEdge : MTLSamplerAddressModeRepeat;
            sd.tAddressMode = desc.clamp_to_edge ? MTLSamplerAddressModeClampToEdge : MTLSamplerAddressModeRepeat;
            sd.rAddressMode = desc.clamp_to_edge ? MTLSamplerAddressModeClampToEdge : MTLSamplerAddressModeRepeat;
            id<MTLSamplerState> s = [device_ newSamplerStateWithDescriptor:sd];
            if (!s) return {};
            uint64_t id = 0;
            {
                std::lock_guard<std::mutex> lk(mtx_);
                id = ++next_id_;
                samplers_[id] = s;
            }
            return {id};
        }
    }

    void destroySampler(GpuSamplerHandle handle) override {
        @autoreleasepool {
            std::lock_guard<std::mutex> lk(mtx_);
            samplers_.erase(handle.id);
        }
    }

    bool loadBinaryArchive(const std::string& path) override {
        @autoreleasepool {
            if (!device_) return false;
            MTLBinaryArchiveDescriptor* ad = [MTLBinaryArchiveDescriptor new];
            ad.url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:path.c_str()]];
            NSError* err = nil;
            id<MTLBinaryArchive> loaded = [device_ newBinaryArchiveWithDescriptor:ad error:&err];
            if (!loaded || err) {
                recordError("Failed to load binary archive `" + path + "`: " +
                            (err ? std::string([[err localizedDescription] UTF8String]) : "unknown"));
                return false;
            }
            archive_ = loaded;
            return true;
        }
    }

    bool saveBinaryArchive(const std::string& path) override {
        @autoreleasepool {
            if (!archive_) return false;
            // Adding a pipeline compiles it again, so only a caller that keeps the archive pays.
            std::vector<id> fresh;
            {
                std::lock_guard<std::mutex> lk(mtx_);
                fresh.swap(unarchived_);
            }
            for (id pd : fresh) {
                NSError* aerr = nil;
                if ([pd isKindOfClass:[MTLComputePipelineDescriptor class]]) {
                    [archive_ addComputePipelineFunctionsWithDescriptor:(MTLComputePipelineDescriptor*)pd error:&aerr];
                } else {
                    [archive_ addRenderPipelineFunctionsWithDescriptor:(MTLRenderPipelineDescriptor*)pd error:&aerr];
                }
            }
            NSURL* url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:path.c_str()]];
            NSError* err = nil;
            return [archive_ serializeToURL:url error:&err] == YES && err == nil;
        }
    }

    GpuComputePipelineHandle createComputePipeline(std::string_view shader_stem,
                                                   std::string_view entry_name,
                                                   bool fail_on_archive_miss) override
    {
        @autoreleasepool {
            const std::string name = std::string(shader_stem) + "::" + std::string(entry_name);
            id<MTLLibrary> lib = loadLibrary(shader_stem);
            if (!lib) return {};
            id<MTLFunction> fn = [lib newFunctionWithName:[NSString stringWithUTF8String:std::string(entry_name).c_str()]];
            if (!fn) {
                recordError("Missing compute entry `" + std::string(entry_name) +
                            "` in `" + std::string(shader_stem) + ".metallib`");
                return {};
            }
            MTLComputePipelineDescriptor* pd = [MTLComputePipelineDescriptor new];
            pd.computeFunction = fn;
            if (archive_) pd.binaryArchives = @[archive_];
            const uint64_t handle = reservePipeline();
            const bool ok = compile([this, handle, pd, name, fail_on_archive_miss] {
                NSError* err = nil;
                id<MTLComputePipelineState> pso =
                    [device_ newComputePipelineStateWithDescriptor:pd
                                                           options:archiveOption(fail_on_archive_miss)
                                                        reflection:nil
                                                             error:&err];
                if (!pso || err) {
                    recordError("Compute pipeline `" + name + "` failed: " +
                                (err ? std::string([[err localizedDescription] UTF8String]) : "unknown"));
                    return false;
                }
                std::lock_guard<std::mutex> lk(mtx_);
                compute_pipelines_[handle] = pso;
                if (archive_ && !fail_on_archive_miss) unarchived_.push_back(pd);
                return true;
            });
            return {ok ? handle : 0};
        }
    }

    GpuRenderPipelineHandle createFullscreenRenderPipeline(std::string_view vs_shader_stem,
                                                           std::string_view vs_entry_name,
                                                           std::string_view fs_shader_stem,
                                                           std::string_view fs_entry_name,
                                                           PixelFormat target_format,
                                                           bool fail_on_archive_miss) override
    {
        @autoreleasepool {
            const std::string name = std::string(fs_shader_stem) + "::" + std::string(fs_entry_name);
            id<MTLLibrary> vlib = loadLibrary(vs_shader_stem);
            id<MTLLibrary> flib = loadLibrary(fs_shader_stem);
            if (!vlib || !flib) return {};
            id<MTLFunction> vfn = [vlib newFunctionWithName:[NSString stringWithUTF8String:std::string(vs_entry_name).c_str()]];
            id<MTLFunction> ffn = [flib newFunctionWithName:[NSString stringWithUTF8String:std::string(fs_entry_name).c_str()]];
            if (!vfn || !ffn) {
                if (!vfn) {
                    recordError("Missing vertex entry `" + std::string(vs_entry_name) +
                                "` in `" + std::string(vs_shader_stem) + ".metallib`");
                } else {
                    recordError("Missing fragment entry `" + std::string(fs_entry_name) +
                                "` in `" + std::string(fs_shader_stem) + ".metallib`");
                }
                return {};
            }

            MTLRenderPipelineDescriptor* pd = [MTLRenderPipelineDescriptor new];
            pd.vertexFunction = vfn;
            pd.fragmentFunction = ffn;
            pd.colorAttachments[0].pixelFormat = toMetalFormat(target_format);
            if (archive_) pd.binaryArchives = @[archive_];
            const uint64_t handle = reservePipeline();
            const bool ok = compile([this, handle, pd, name, fail_on_archive_miss] {
                NSError* err = nil;
                id<MTLRenderPipelineState> pso =
                    [device_ newRenderPipelineStateWithDescriptor:pd
                                                          options:archiveOption(fail_on_archive_miss)
                                                       reflection:nil
                                                            error:&err];
                if (!pso || err) {
                    recordError("Render pipeline `" + name + "` failed: " +
                                (err ? std::string([[err localizedDescription] UTF8String]) : "unknown"));
                    return false;
                }
                std::lock_guard<std::mutex> lk(mtx_);
                render_pipelines_[handle] = pso;
                if (archive_ && !fail_on_archive_miss) unarchived_.push_back(pd);
                return true;
            });
            return {ok ? handle : 0};
        }
    }

    void beginPipelineBatch() override {
        if (batch_) return;
        batch_ = dispatch_group_create();
        batch_failed_ = false;
#if TARGET_OS_OSX
        if (@available(macOS 13.3, *)) device_.shouldMaximizeConcurrentCompilation = YES;
#endif
    }

    bool endPipelineBatch() override {
        if (!batch_) return true;
        dispatch_group_wait(batch_, DISPATCH_TIME_FOREVER);
        batch_ = nil;
#if TARGET_OS_OSX
        if (@available(macOS 13.3, *)) device_.shouldMaximizeConcurrentCompilation = NO;
#endif
        return !batch_failed_;
    }

    bool submitAndWait(const std::function<void(IGpuCommandEncoder&)>& record,
                       DispatchStats* out_stats) override
    {
        return submitOnQueue(nullptr, true, record, out_stats);
    }

    bool submitOnQueue(void* external_queue,
                       bool wait_for_completion,
                       const std::function<void(IGpuCommandEncoder&)>& record,
                       DispatchStats* out_stats) override
    {
        @autoreleasepool {
            id<MTLCommandQueue> q = external_queue ? (__bridge id<MTLCommandQueue>)external_queue : queue_;
            if (!q) return false;
            if (external_queue && q.device != device_) {
                std::cerr << "[FilmCompute/Metal] external MTLCommandQueue belongs to a different MTLDevice\n";
                return false;
            }
            auto t0 = std::chrono::steady_clock::now();
            id<MTLCommandBuffer> cb = [q commandBuffer];
            if (!cb) return false;
            MetalCommandEncoder enc(*this, cb);
            record(enc);
            enc.endActiveComputeEncoder();
            if (enc.hadError()) {
                std::cerr << "[FilmCompute/Metal] submitOnQueue aborted: command encoder recorded invalid resource/pipeline binding\n";
                return false;
            }
            [cb commit];
            auto t1 = std::chrono::steady_clock::now();
            if (wait_for_completion) {
                [cb waitUntilCompleted];
                if (out_stats) {
                    out_stats->cpu_submit_ms = std::chrono::duration<double, std::milli>(t1 - t0).count();
                    double gs = cb.GPUStartTime;
                    double ge = cb.GPUEndTime;
                    out_stats->gpu_ms = (ge > gs) ? ((ge - gs) * 1000.0) : 0.0;
                }
                if (cb.status != MTLCommandBufferStatusCompleted) {
                    NSError* err = cb.error;
                    std::cerr << "[FilmCompute/Metal] command buffer failed (status="
                              << static_cast<long>(cb.status) << "): "
                              << (err ? [[err localizedDescription] UTF8String] : "unknown") << "\n";
                    return false;
                }
                return true;
            }
            if (out_stats) {
                out_stats->cpu_submit_ms = std::chrono::duration<double, std::milli>(t1 - t0).count();
                out_stats->gpu_ms = 0.0;
            }
            return true;
        }
    }

    bool encodeIntoExternalCommandBuffer(void* external_cmd_buf,
                                         const std::function<void(IGpuCommandEncoder&)>& record) override
    {
        @autoreleasepool {
            if (!external_cmd_buf) return false;
            id<MTLCommandBuffer> cb = (__bridge id<MTLCommandBuffer>)external_cmd_buf;
            if (!cb || cb.device != device_) {
                std::cerr << "[FilmCompute/Metal] external MTLCommandBuffer is nil or belongs to a different MTLDevice\n";
                return false;
            }
            MetalCommandEncoder enc(*this, cb);
            record(enc);
            enc.endActiveComputeEncoder();
            if (enc.hadError()) {
                std::cerr << "[FilmCompute/Metal] encodeIntoExternalCommandBuffer recorded invalid resource/pipeline binding\n";
                return false;
            }
            return true;
        }
    }

    void trimScratch() override {
        @autoreleasepool {
            std::lock_guard<std::mutex> slk(staging_mtx_);
            staging_buf_ = nil;
        }
    }

    bool ensureOfxPipelines() {
        std::lock_guard<std::mutex> lk(mtx_);
        if (ofx_in_pso_ && ofx_out_pso_) return true;
        if (!device_) return false;
        static NSString* const kSrc = @R"(
#include <metal_stdlib>
using namespace metal;
struct OfxIoParams {
    uint width;
    uint height;
    uint row_stride_floats4;
    uint flip_y;
    uint transfer_mode;
    uint flags;       // bit 0 = premultiplied alpha, bit 1 = fit gamut on egress
    uint has_alpha_tex;
    uint pad2;
    float4 m0;
    float4 m1;
    float4 m2;
};
static inline float toLin(uint mode, float v) {
    if (!isfinite(v)) return 0.0f;
    float s = (v < 0.0f) ? -1.0f : 1.0f;
    float a = fabs(v);
    if (mode == 1u) return s * pow(a, 2.4f);
    if (mode == 2u) return s * ((a <= 0.04045f) ? (a / 12.92f) : pow((a + 0.055f) / 1.055f, 2.4f));
    if (mode == 3u) return (v <= 0.02740668f) ? (v / 10.44426855f) : (exp2(v / 0.07329248f - 7.0f) - 0.0075f);
    if (mode == 4u) return (v <= 0.155251141552511f) ? ((v - 0.0729055341958355f) / 10.5402377416545f) : exp2(v * 17.52f - 9.72f);
    // Camera log curves (10u + CameraLogCurve.rawValue, scene reflectance with 18% grey = 0.18).
    if (mode == 10u) { // Apple Log / Apple Log 2
        if (v >= 0.20855531595f) return exp2((v - 0.69336945f) / 0.08550479f) - 0.00964052f;
        return (v >= 0.0f) ? (sqrt(v / 47.28711236f) - 0.05641088f) : -0.05641088f;
    }
    if (mode == 11u) { // Sony S-Log3
        float c = v * 1023.0f;
        if (c >= 171.2102946929f) return pow(10.0f, (c - 420.0f) / 261.5f) * 0.19f - 0.01f;
        return (c - 95.0f) * 0.01125f / (171.2102946929f - 95.0f);
    }
    if (mode == 12u) { // Sony S-Log2
        float y = (v * 1023.0f - 64.0f) / 876.0f;
        const float toe = 0.030001222851889303f;
        float x = (y >= toe) ? (pow(10.0f, (y - 0.616596f - 0.03f) / 0.432699f) - 0.037584f) : ((y - toe) / 5.0f);
        return x * 0.9f * (219.0f / 155.0f);
    }
    if (mode == 13u) { // BT.2100 HLG
        float sig = clamp(v, 0.0f, 1.0f);
        float scene = (sig <= 0.5f)
            ? (sig * sig / 3.0f)
            : ((exp((sig - 0.55991073f) / 0.17883277f) + 0.28466892f) / 12.0f);
        return scene * 3.39670586f;
    }
    if (mode == 14u) { // Fujifilm F-Log
        if (v >= 0.100537775223865f) return (pow(10.0f, (v - 0.790453f) / 0.344676f) - 0.009468f) / 0.555556f;
        return (v - 0.092864f) / 8.735631f;
    }
    if (mode == 15u) { // Fujifilm F-Log2 / F-Log2 C
        if (v >= 0.100686685370811f) return (pow(10.0f, (v - 0.384316f) / 0.245281f) - 0.064829f) / 5.555556f;
        return (v - 0.092864f) / 8.799461f;
    }
    if (mode == 16u) { // Panasonic V-Log
        if (v >= 0.181f) return pow(10.0f, (v - 0.598206f) / 0.241514f) - 0.00873f;
        return (v - 0.125f) / 5.6f;
    }
    if (mode == 17u) { // DJI D-Log
        if (v > 0.14f) return (pow(10.0f, 3.89616f * v - 2.27752f) - 0.0108f) / 0.9892f;
        return (v - 0.0929f) / 6.025f;
    }
    if (mode == 18u) { // DJI D-Log 2
        const float h = 475.0f;
        const float ca = 16.285770761945304f;
        const float k1 = 0.059439938321493f;
        const float b1 = 0.304985337243402f;
        const float k2 = 2.960935245492250f;
        const float b2 = 0.148314799066323f;
        const float in_limit2 = 0.028961695254132f;
        if (v >= b1) return (h / (exp2(ca) - 1.0f)) * (exp2(ca * v) - 1.0f);
        if (v >= b2) return exp2((v - b1) / k1) * 0.18f;
        return (v - b2) / k2 + in_limit2;
    }
    if (mode == 19u) { // Nikon N-Log
        float c = v * 1023.0f;
        if (c < 452.0f) {
            float t = c / 650.0f;
            return t * t * t - 0.0075f;
        }
        return exp((c - 619.0f) / 150.0f);
    }
    return v;
}
static inline float fromLin(uint mode, float v) {
    if (!isfinite(v)) return 0.0f;
    float s = (v < 0.0f) ? -1.0f : 1.0f;
    float a = fabs(v);
    if (mode == 1u) return s * pow(a, 1.0f / 2.4f);
    if (mode == 2u) return s * ((a <= 0.0031308f) ? (a * 12.92f) : (1.055f * pow(a, 1.0f / 2.4f) - 0.055f));
    if (mode == 3u) return (v <= 0.00262409f) ? (v * 10.44426855f) : ((log2(max(v + 0.0075f, 1e-12f)) + 7.0f) * 0.07329248f);
    if (mode == 4u) return (v <= 0.0078125f) ? (v * 10.5402377416545f + 0.0729055341958355f) : ((log2(max(v, 1e-12f)) + 9.72f) / 17.52f);
    return v;
}
kernel void ofx_buf_to_tex(device const float4* src [[buffer(0)]],
                           constant OfxIoParams& p [[buffer(1)]],
                           texture2d<float, access::write> dst [[texture(0)]],
                           uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= p.width || gid.y >= p.height) return;
    uint sy = p.flip_y ? (p.height - 1u - gid.y) : gid.y;
    float4 c = src[sy * p.row_stride_floats4 + gid.x];
    float a = isfinite(c.w) ? c.w : 1.0f;
    float3 rgb = c.xyz;
    if ((p.flags & 1u) != 0u) {
        rgb = (a > 1e-6f) ? (rgb / a) : float3(0.0f);
    }
    float3 lin = float3(toLin(p.transfer_mode, rgb.x), toLin(p.transfer_mode, rgb.y), toLin(p.transfer_mode, rgb.z));
    lin = select(float3(0.0f), lin, isfinite(lin));
    float3 out = float3(dot(p.m0.xyz, lin), dot(p.m1.xyz, lin), dot(p.m2.xyz, lin));
    out = select(float3(0.0f), out, isfinite(out));
    dst.write(float4(out, a), gid);
}
kernel void ofx_tex_to_buf(texture2d<float, access::read> src [[texture(0)]],
                           texture2d<float, access::read> alpha_src [[texture(1)]],
                           device float4* dst [[buffer(0)]],
                           constant OfxIoParams& p [[buffer(1)]],
                           uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= p.width || gid.y >= p.height) return;
    float4 c = src.read(gid);
    float a = (p.has_alpha_tex != 0u) ? alpha_src.read(gid).w : c.w;
    if (!isfinite(a)) a = 1.0f;
    float3 lin = float3(dot(p.m0.xyz, c.xyz), dot(p.m1.xyz, c.xyz), dot(p.m2.xyz, c.xyz));
    if ((p.flags & 2u) != 0u) {
        // Luminance-preserving gamut fit (pulls negative components cleanly to 0 along neutral axis)
        float y = max(0.2126f * lin.x + 0.7152f * lin.y + 0.0722f * lin.z, 0.0f);
        float mn = min(lin.x, min(lin.y, lin.z));
        if (mn < 0.0f && y > 0.0f) {
            float t = y / (y - mn);
            lin = max(float3(y) + t * (lin - float3(y)), float3(0.0f));
        } else {
            lin = max(lin, float3(0.0f));
        }
    }
    float3 enc = float3(fromLin(p.transfer_mode, lin.x), fromLin(p.transfer_mode, lin.y), fromLin(p.transfer_mode, lin.z));
    if ((p.flags & 1u) != 0u) {
        enc *= clamp(a, 0.0f, 1.0f);
    }
    uint dy = p.flip_y ? (p.height - 1u - gid.y) : gid.y;
    dst[dy * p.row_stride_floats4 + gid.x] = float4(enc, a);
}
)";
        NSError* err = nil;
        MTLCompileOptions* opts = [MTLCompileOptions new];
        if (@available(macOS 15.0, *)) {
            opts.mathMode = MTLMathModeSafe;
        } else {
            opts.fastMathEnabled = NO;
        }
        id<MTLLibrary> lib = [device_ newLibraryWithSource:kSrc options:opts error:&err];
        if (!lib || err) return false;
        ofx_in_pso_  = [device_ newComputePipelineStateWithFunction:[lib newFunctionWithName:@"ofx_buf_to_tex"] error:&err];
        ofx_out_pso_ = [device_ newComputePipelineStateWithFunction:[lib newFunctionWithName:@"ofx_tex_to_buf"] error:&err];
        return ofx_in_pso_ != nil && ofx_out_pso_ != nil;
    }
    id<MTLComputePipelineState> ofxInPso() const noexcept { std::lock_guard<std::mutex> lk(mtx_); return ofx_in_pso_; }
    id<MTLComputePipelineState> ofxOutPso() const noexcept { std::lock_guard<std::mutex> lk(mtx_); return ofx_out_pso_; }
    id<MTLDevice> mtlDevice() const noexcept { return device_; }

    uint64_t allocatedTextureBytes() const noexcept override { std::lock_guard<std::mutex> lk(mtx_); return allocated_tex_bytes_; }
    uint64_t allocatedBufferBytes() const noexcept override { std::lock_guard<std::mutex> lk(mtx_); return allocated_buf_bytes_; }
    uint64_t peakTextureBytes() const noexcept override { std::lock_guard<std::mutex> lk(mtx_); return peak_tex_bytes_; }
    void     resetPeakTextureBytes() noexcept override { std::lock_guard<std::mutex> lk(mtx_); peak_tex_bytes_ = allocated_tex_bytes_ + allocated_buf_bytes_; }

    std::string lastError() const override {
        std::lock_guard<std::mutex> lk(mtx_);
        return last_error_;
    }
    void clearLastError() override {
        std::lock_guard<std::mutex> lk(mtx_);
        last_error_.clear();
    }

    // Internal accessors for MetalCommandEncoder (thread-safe value copies!)
    id<MTLTexture> lookupTex(GpuTextureHandle h) const noexcept {
        std::lock_guard<std::mutex> lk(mtx_);
        auto it = textures_.find(h.id);
        return (it != textures_.end()) ? it->second.tex : nil;
    }
    id<MTLBuffer> lookupBuf(GpuBufferHandle h) const noexcept {
        std::lock_guard<std::mutex> lk(mtx_);
        auto it = buffers_.find(h.id);
        return (it != buffers_.end()) ? it->second.buf : nil;
    }
    bool lookupBufRecord(GpuBufferHandle h, MetalBufferRecord& out) const noexcept {
        std::lock_guard<std::mutex> lk(mtx_);
        auto it = buffers_.find(h.id);
        if (it == buffers_.end()) return false;
        out = it->second;
        return true;
    }
    id<MTLComputePipelineState> lookupCompute(GpuComputePipelineHandle h) const noexcept {
        std::lock_guard<std::mutex> lk(mtx_);
        auto it = compute_pipelines_.find(h.id);
        return (it != compute_pipelines_.end()) ? it->second : nil;
    }
    id<MTLRenderPipelineState> lookupRender(GpuRenderPipelineHandle h) const noexcept {
        std::lock_guard<std::mutex> lk(mtx_);
        auto it = render_pipelines_.find(h.id);
        return (it != render_pipelines_.end()) ? it->second : nil;
    }
    id<MTLSamplerState> lookupSampler(GpuSamplerHandle h) const noexcept {
        std::lock_guard<std::mutex> lk(mtx_);
        auto it = samplers_.find(h.id);
        return (it != samplers_.end()) ? it->second : nil;
    }

private:
    void recordError(const std::string& msg) {
        std::cerr << "[FilmCompute/Metal] " << msg << "\n";
        std::lock_guard<std::mutex> lk(mtx_);
        if (last_error_.empty()) {
            last_error_ = msg;
        }
    }

    uint64_t reservePipeline() {
        std::lock_guard<std::mutex> lk(mtx_);
        return ++next_id_;
    }

    /// Runs a compile now, or beside the others of an open batch, which then reports its failure.
    bool compile(std::function<bool()> work) {
        if (!batch_) return work();
        dispatch_group_async(batch_, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            @autoreleasepool {
                if (!work()) batch_failed_ = true;
            }
        });
        return true;
    }

    static MTLPipelineOption archiveOption(bool fail_on_archive_miss) {
        return fail_on_archive_miss ? MTLPipelineOptionFailOnBinaryArchiveMiss : MTLPipelineOptionNone;
    }

    id<MTLLibrary> loadLibrary(std::string_view stem) {
        std::string key(stem);
        {
            std::lock_guard<std::mutex> lk(mtx_);
            auto it = libraries_.find(key);
            if (it != libraries_.end()) return it->second;
        }
        std::string path = shader_dir_ + "/" + key + ".metallib";
        NSURL* url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:path.c_str()]];
        NSError* err = nil;
        id<MTLLibrary> lib = [device_ newLibraryWithURL:url error:&err];
        if (!lib || err) {
            recordError("Failed to load `" + path + "`: " +
                        (err ? std::string([[err localizedDescription] UTF8String]) : "unknown"));
            return nil;
        }
        std::lock_guard<std::mutex> lk(mtx_);
        libraries_[key] = lib;
        return lib;
    }

    id<MTLBuffer> ensureStagingBufferLocked(NSUInteger needBytes) {
        if (staging_buf_ && staging_buf_.length >= needBytes) return staging_buf_;
        staging_buf_ = [device_ newBufferWithLength:needBytes options:MTLResourceStorageModeShared];
        return staging_buf_;
    }

    mutable std::mutex          mtx_;
    std::mutex                  staging_mtx_;

    std::string                 shader_dir_;
    std::string                 last_error_;
    id<MTLDevice>               device_  = nil;
    id<MTLCommandQueue>         queue_   = nil;
    id<MTLBinaryArchive>        archive_ = nil;
    /// The descriptors compiled since the archive was last written, which it does not hold yet.
    std::vector<id>             unarchived_;
    dispatch_group_t            batch_ = nil;
    std::atomic<bool>           batch_failed_{false};
    id<MTLBuffer>               staging_buf_ = nil;
    id<MTLComputePipelineState> ofx_in_pso_  = nil;
    id<MTLComputePipelineState> ofx_out_pso_ = nil;
    uint64_t             next_id_ = 0;
    uint64_t             allocated_tex_bytes_ = 0;
    uint64_t             allocated_buf_bytes_ = 0;
    uint64_t             peak_tex_bytes_      = 0;

    std::unordered_map<uint64_t, MetalTextureRecord>           textures_;
    std::unordered_map<uint64_t, MetalBufferRecord>            buffers_;
    std::unordered_map<uint64_t, id<MTLComputePipelineState>>  compute_pipelines_;
    std::unordered_map<uint64_t, id<MTLRenderPipelineState>>   render_pipelines_;
    std::unordered_map<uint64_t, id<MTLSamplerState>>          samplers_;
    std::unordered_map<std::string, id<MTLLibrary>>            libraries_;
};

void MetalCommandEncoder::dispatchCompute(GpuComputePipelineHandle pipeline,
                                          const BindGroup& bindings,
                                          uint32_t grid_w,
                                          uint32_t grid_h,
                                          uint32_t grid_d,
                                          uint32_t tg_w,
                                          uint32_t tg_h,
                                          uint32_t tg_d)
{
    @autoreleasepool {
        id<MTLComputePipelineState> pso = dev_.lookupCompute(pipeline);
        if (!pso || grid_w == 0 || grid_h == 0 || grid_d == 0 || tg_w == 0 || tg_h == 0 || tg_d == 0) {
            had_error_ = true;
            return;
        }
        if (!active_compute_enc_) {
            active_compute_enc_ = [cmd_ computeCommandEncoder];
        }
        id<MTLComputeCommandEncoder> enc = active_compute_enc_;
        [enc setComputePipelineState:pso];
        for (size_t i = 0; i < bindings.buffers.size(); ++i) {
            if (bindings.buffers[i].inline_data && bindings.buffers[i].inline_size > 0) {
                if (bindings.buffers[i].inline_size > 4096u) { had_error_ = true; endActiveComputeEncoder(); return; }
                [enc setBytes:bindings.buffers[i].inline_data
                       length:static_cast<NSUInteger>(bindings.buffers[i].inline_size)
                      atIndex:i];
                continue;
            }
            MetalBufferRecord rec{};
            if (!dev_.lookupBufRecord(bindings.buffers[i].buffer, rec) || !rec.buf) { had_error_ = true; endActiveComputeEncoder(); return; }
            const uint32_t usageBits = static_cast<uint32_t>(rec.desc.usage);
            const bool inlineUniform = ((usageBits & static_cast<uint32_t>(BufferUsage::Uniform)) != 0u) &&
                                       ((usageBits & static_cast<uint32_t>(BufferUsage::Storage)) == 0u) &&
                                       bindings.buffers[i].offset == 0 &&
                                       rec.desc.size_bytes > 0 && rec.desc.size_bytes <= 4096 &&
                                       rec.buf.contents != nullptr;
            if (inlineUniform) {
                [enc setBytes:rec.buf.contents length:static_cast<NSUInteger>(rec.desc.size_bytes) atIndex:i];
            } else {
                [enc setBuffer:rec.buf offset:bindings.buffers[i].offset atIndex:i];
            }
        }
        for (size_t i = 0; i < bindings.textures.size(); ++i) {
            id<MTLTexture> t = dev_.lookupTex(bindings.textures[i].texture);
            if (!t) { had_error_ = true; endActiveComputeEncoder(); return; }
            [enc setTexture:t atIndex:i];
        }
        for (size_t i = 0; i < bindings.samplers.size(); ++i) {
            id<MTLSamplerState> s = dev_.lookupSampler(bindings.samplers[i].sampler);
            if (!s) { had_error_ = true; endActiveComputeEncoder(); return; }
            [enc setSamplerState:s atIndex:i];
        }
        // Always launch full uniform threadgroups (matching WebGPU & Vulkan dispatchWorkgroups!)
        // so threadgroup-shared reductions (e.g., FilmStats) never see partial edge threadgroups.
        MTLSize tgCount = MTLSizeMake((grid_w + tg_w - 1u) / tg_w,
                                      (grid_h + tg_h - 1u) / tg_h,
                                      (grid_d + tg_d - 1u) / tg_d);
        [enc dispatchThreadgroups:tgCount threadsPerThreadgroup:MTLSizeMake(tg_w, tg_h, tg_d)];
    }
}

void MetalCommandEncoder::drawFullscreenFragment(GpuRenderPipelineHandle pipeline,
                                                 GpuTextureHandle color_target,
                                                 const BindGroup& bindings)
{
    @autoreleasepool {
        endActiveComputeEncoder();
        id<MTLRenderPipelineState> pso = dev_.lookupRender(pipeline);
        id<MTLTexture> target = dev_.lookupTex(color_target);
        if (!pso || !target) { had_error_ = true; return; }

        MTLRenderPassDescriptor* rpd = [MTLRenderPassDescriptor renderPassDescriptor];
        rpd.colorAttachments[0].texture     = target;
        rpd.colorAttachments[0].loadAction  = MTLLoadActionDontCare;
        rpd.colorAttachments[0].storeAction = MTLStoreActionStore;

        id<MTLRenderCommandEncoder> enc = [cmd_ renderCommandEncoderWithDescriptor:rpd];
        [enc setRenderPipelineState:pso];
        for (size_t i = 0; i < bindings.buffers.size(); ++i) {
            if (bindings.buffers[i].inline_data && bindings.buffers[i].inline_size > 0) {
                if (bindings.buffers[i].inline_size > 4096u) { had_error_ = true; [enc endEncoding]; return; }
                [enc setFragmentBytes:bindings.buffers[i].inline_data
                               length:static_cast<NSUInteger>(bindings.buffers[i].inline_size)
                              atIndex:i];
                continue;
            }
            MetalBufferRecord rec{};
            if (!dev_.lookupBufRecord(bindings.buffers[i].buffer, rec) || !rec.buf) { had_error_ = true; [enc endEncoding]; return; }
            const uint32_t usageBits = static_cast<uint32_t>(rec.desc.usage);
            const bool inlineUniform = ((usageBits & static_cast<uint32_t>(BufferUsage::Uniform)) != 0u) &&
                                       ((usageBits & static_cast<uint32_t>(BufferUsage::Storage)) == 0u) &&
                                       bindings.buffers[i].offset == 0 &&
                                       rec.desc.size_bytes > 0 && rec.desc.size_bytes <= 4096 &&
                                       rec.buf.contents != nullptr;
            if (inlineUniform) {
                [enc setFragmentBytes:rec.buf.contents length:static_cast<NSUInteger>(rec.desc.size_bytes) atIndex:i];
            } else {
                [enc setFragmentBuffer:rec.buf offset:bindings.buffers[i].offset atIndex:i];
            }
        }
        for (size_t i = 0; i < bindings.textures.size(); ++i) {
            id<MTLTexture> t = dev_.lookupTex(bindings.textures[i].texture);
            if (!t) { had_error_ = true; [enc endEncoding]; return; }
            [enc setFragmentTexture:t atIndex:i];
        }
        for (size_t i = 0; i < bindings.samplers.size(); ++i) {
            id<MTLSamplerState> s = dev_.lookupSampler(bindings.samplers[i].sampler);
            if (!s) { had_error_ = true; [enc endEncoding]; return; }
            [enc setFragmentSamplerState:s atIndex:i];
        }
        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [enc endEncoding];
    }
}

void MetalCommandEncoder::drawSubrectFragment(GpuRenderPipelineHandle pipeline,
                                              GpuTextureHandle color_target,
                                              uint32_t dst_x,
                                              uint32_t dst_y,
                                              uint32_t dst_w,
                                              uint32_t dst_h,
                                              const BindGroup& bindings)
{
    @autoreleasepool {
        endActiveComputeEncoder();
        id<MTLRenderPipelineState> pso = dev_.lookupRender(pipeline);
        id<MTLTexture> target = dev_.lookupTex(color_target);
        if (!pso || !target || dst_w == 0 || dst_h == 0 ||
            dst_x >= target.width || dst_y >= target.height ||
            dst_w > target.width - dst_x || dst_h > target.height - dst_y) {
            had_error_ = true;
            return;
        }

        MTLRenderPassDescriptor* rpd = [MTLRenderPassDescriptor renderPassDescriptor];
        rpd.colorAttachments[0].texture     = target;
        rpd.colorAttachments[0].loadAction  = MTLLoadActionLoad;
        rpd.colorAttachments[0].storeAction = MTLStoreActionStore;

        id<MTLRenderCommandEncoder> enc = [cmd_ renderCommandEncoderWithDescriptor:rpd];
        MTLViewport vp{
            static_cast<double>(dst_x), static_cast<double>(dst_y),
            static_cast<double>(dst_w), static_cast<double>(dst_h),
            0.0, 1.0
        };
        MTLScissorRect sc{dst_x, dst_y, dst_w, dst_h};
        [enc setViewport:vp];
        [enc setScissorRect:sc];
        [enc setRenderPipelineState:pso];
        for (size_t i = 0; i < bindings.buffers.size(); ++i) {
            if (bindings.buffers[i].inline_data && bindings.buffers[i].inline_size > 0) {
                if (bindings.buffers[i].inline_size > 4096u) { had_error_ = true; [enc endEncoding]; return; }
                [enc setFragmentBytes:bindings.buffers[i].inline_data
                               length:static_cast<NSUInteger>(bindings.buffers[i].inline_size)
                              atIndex:i];
                continue;
            }
            MetalBufferRecord rec{};
            if (!dev_.lookupBufRecord(bindings.buffers[i].buffer, rec) || !rec.buf) { had_error_ = true; [enc endEncoding]; return; }
            const uint32_t usageBits = static_cast<uint32_t>(rec.desc.usage);
            const bool inlineUniform = ((usageBits & static_cast<uint32_t>(BufferUsage::Uniform)) != 0u) &&
                                       ((usageBits & static_cast<uint32_t>(BufferUsage::Storage)) == 0u) &&
                                       bindings.buffers[i].offset == 0 &&
                                       rec.desc.size_bytes > 0 && rec.desc.size_bytes <= 4096 &&
                                       rec.buf.contents != nullptr;
            if (inlineUniform) {
                [enc setFragmentBytes:rec.buf.contents length:static_cast<NSUInteger>(rec.desc.size_bytes) atIndex:i];
            } else {
                [enc setFragmentBuffer:rec.buf offset:bindings.buffers[i].offset atIndex:i];
            }
        }
        for (size_t i = 0; i < bindings.textures.size(); ++i) {
            id<MTLTexture> t = dev_.lookupTex(bindings.textures[i].texture);
            if (!t) { had_error_ = true; [enc endEncoding]; return; }
            [enc setFragmentTexture:t atIndex:i];
        }
        for (size_t i = 0; i < bindings.samplers.size(); ++i) {
            id<MTLSamplerState> s = dev_.lookupSampler(bindings.samplers[i].sampler);
            if (!s) { had_error_ = true; [enc endEncoding]; return; }
            [enc setFragmentSamplerState:s atIndex:i];
        }
        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [enc endEncoding];
    }
}

void MetalCommandEncoder::copyTexture2DRegion(GpuTextureHandle src_tex,
                                              uint32_t src_x,
                                              uint32_t src_y,
                                              GpuTextureHandle dst_tex,
                                              uint32_t dst_x,
                                              uint32_t dst_y,
                                              uint32_t width,
                                              uint32_t height)
{
    @autoreleasepool {
        endActiveComputeEncoder();
        id<MTLTexture> src = dev_.lookupTex(src_tex);
        id<MTLTexture> dst = dev_.lookupTex(dst_tex);
        if (!src || !dst || width == 0 || height == 0 ||
            src.pixelFormat != dst.pixelFormat ||
            src_x >= src.width || src_y >= src.height ||
            width > src.width - src_x || height > src.height - src_y ||
            dst_x >= dst.width || dst_y >= dst.height ||
            width > dst.width - dst_x || height > dst.height - dst_y) {
            had_error_ = true;
            return;
        }
        id<MTLBlitCommandEncoder> blit = [cmd_ blitCommandEncoder];
        [blit copyFromTexture:src
                  sourceSlice:0
                  sourceLevel:0
                 sourceOrigin:MTLOriginMake(src_x, src_y, 0)
                   sourceSize:MTLSizeMake(width, height, 1)
                    toTexture:dst
             destinationSlice:0
             destinationLevel:0
            destinationOrigin:MTLOriginMake(dst_x, dst_y, 0)];
        [blit endEncoding];
    }
}

void MetalCommandEncoder::copyBufferToTexture2D(GpuBufferHandle src_buffer,
                                                uint64_t src_offset,
                                                uint32_t bytes_per_row,
                                                GpuTextureHandle dst_tex,
                                                uint32_t width,
                                                uint32_t height)
{
    @autoreleasepool {
        endActiveComputeEncoder();
        id<MTLBuffer> buf = dev_.lookupBuf(src_buffer);
        id<MTLTexture> tex = dev_.lookupTex(dst_tex);
        if (!buf || !tex) { had_error_ = true; return; }
        id<MTLBlitCommandEncoder> blit = [cmd_ blitCommandEncoder];
        [blit copyFromBuffer:buf
                sourceOffset:src_offset
           sourceBytesPerRow:bytes_per_row
         sourceBytesPerImage:static_cast<NSUInteger>(bytes_per_row) * height
                  sourceSize:MTLSizeMake(width, height, 1)
                   toTexture:tex
            destinationSlice:0
            destinationLevel:0
           destinationOrigin:MTLOriginMake(0, 0, 0)];
        [blit endEncoding];
    }
}

void MetalCommandEncoder::copyBufferToTexture3D(GpuBufferHandle src_buffer,
                                                uint64_t src_offset,
                                                uint32_t bytes_per_row,
                                                uint32_t bytes_per_image,
                                                GpuTextureHandle dst_tex,
                                                uint32_t width,
                                                uint32_t height,
                                                uint32_t depth)
{
    @autoreleasepool {
        endActiveComputeEncoder();
        id<MTLBuffer> buf = dev_.lookupBuf(src_buffer);
        id<MTLTexture> tex = dev_.lookupTex(dst_tex);
        if (!buf || !tex) { had_error_ = true; return; }
        id<MTLBlitCommandEncoder> blit = [cmd_ blitCommandEncoder];
        [blit copyFromBuffer:buf
                sourceOffset:src_offset
           sourceBytesPerRow:bytes_per_row
         sourceBytesPerImage:bytes_per_image
                  sourceSize:MTLSizeMake(width, height, depth)
                   toTexture:tex
            destinationSlice:0
            destinationLevel:0
           destinationOrigin:MTLOriginMake(0, 0, 0)];
        [blit endEncoding];
    }
}

void MetalCommandEncoder::clearBuffer(GpuBufferHandle buffer, uint64_t offset, uint64_t size_bytes) {
    @autoreleasepool {
        endActiveComputeEncoder();
        id<MTLBuffer> buf = dev_.lookupBuf(buffer);
        if (!buf) { had_error_ = true; return; }
        if (size_bytes == 0) return;
        id<MTLBlitCommandEncoder> blit = [cmd_ blitCommandEncoder];
        [blit fillBuffer:buf range:NSMakeRange(offset, size_bytes) value:0];
        [blit endEncoding];
    }
}

namespace {
struct OfxIoParamsMetal {
    uint32_t width;
    uint32_t height;
    uint32_t row_stride_floats4;
    uint32_t flip_y;
    uint32_t transfer_mode;
    uint32_t flags;
    uint32_t has_alpha_tex;
    uint32_t pad2;
    float    m0[4];
    float    m1[4];
    float    m2[4];
};
inline bool makeOfxIoParams(uint32_t w, uint32_t h, uint32_t row_stride_bytes,
                            bool flip_y, uint32_t transfer_mode, const float* mat3x3,
                            uint32_t flags, bool has_alpha_tex, OfxIoParamsMetal& p) {
    p = {};
    if (w == 0u || h == 0u) return false;
    uint32_t strideFloats4 = w;
    if (row_stride_bytes != 0u) {
        if (row_stride_bytes < w * 16u || (row_stride_bytes % 16u) != 0u) {
            return false; // Reject invalid / unaligned row stride instead of silently shearing!
        }
        strideFloats4 = row_stride_bytes / 16u;
    }
    p.width = w;
    p.height = h;
    p.row_stride_floats4 = strideFloats4;
    p.flip_y = flip_y ? 1u : 0u;
    p.transfer_mode = transfer_mode;
    p.flags = flags;
    p.has_alpha_tex = has_alpha_tex ? 1u : 0u;
    if (mat3x3) {
        p.m0[0] = mat3x3[0]; p.m0[1] = mat3x3[1]; p.m0[2] = mat3x3[2];
        p.m1[0] = mat3x3[3]; p.m1[1] = mat3x3[4]; p.m1[2] = mat3x3[5];
        p.m2[0] = mat3x3[6]; p.m2[1] = mat3x3[7]; p.m2[2] = mat3x3[8];
    } else {
        p.m0[0] = 1.0f; p.m1[1] = 1.0f; p.m2[2] = 1.0f;
    }
    return true;
}
} // namespace

bool MetalCommandEncoder::ofxMetalBufferToTexture(void* src_mtl_buffer, uint32_t row_stride_bytes, bool flip_y,
                                                  uint32_t transfer_mode, const float* mat3x3,
                                                  GpuTextureHandle dst_tex, uint32_t flags) {
    @autoreleasepool {
        endActiveComputeEncoder();
        id<MTLBuffer> src = (__bridge id<MTLBuffer>)src_mtl_buffer;
        id<MTLTexture> dst = dev_.lookupTex(dst_tex);
        if (!src || !dst || src.device != dev_.mtlDevice() || !dev_.ensureOfxPipelines()) {
            had_error_ = true;
            return false;
        }
        OfxIoParamsMetal p{};
        if (!makeOfxIoParams(static_cast<uint32_t>(dst.width), static_cast<uint32_t>(dst.height),
                             row_stride_bytes, flip_y, transfer_mode, mat3x3, flags, false, p)) {
            had_error_ = true;
            return false;
        }
        if (static_cast<uint64_t>(p.row_stride_floats4) * p.height * 16ull > src.length) {
            had_error_ = true;
            return false;
        }
        id<MTLComputeCommandEncoder> enc = [cmd_ computeCommandEncoder];
        [enc setComputePipelineState:dev_.ofxInPso()];
        [enc setBuffer:src offset:0 atIndex:0];
        [enc setBytes:&p length:sizeof(p) atIndex:1];
        [enc setTexture:dst atIndex:0];
        MTLSize tgs = MTLSizeMake((p.width + 15u) / 16u, (p.height + 15u) / 16u, 1u);
        [enc dispatchThreadgroups:tgs threadsPerThreadgroup:MTLSizeMake(16u, 16u, 1u)];
        [enc endEncoding];
        return true;
    }
}

bool MetalCommandEncoder::ofxTextureToMetalBuffer(GpuTextureHandle src_tex, void* dst_mtl_buffer,
                                                  uint32_t row_stride_bytes, bool flip_y,
                                                  uint32_t transfer_mode, const float* mat3x3,
                                                  GpuTextureHandle alpha_src_tex, uint32_t flags) {
    @autoreleasepool {
        endActiveComputeEncoder();
        id<MTLTexture> src = dev_.lookupTex(src_tex);
        id<MTLBuffer> dst = (__bridge id<MTLBuffer>)dst_mtl_buffer;
        if (!src || !dst || dst.device != dev_.mtlDevice() || !dev_.ensureOfxPipelines()) {
            had_error_ = true;
            return false;
        }
        id<MTLTexture> alphaTex = alpha_src_tex.valid() ? dev_.lookupTex(alpha_src_tex) : nil;
        const bool hasAlpha = (alphaTex != nil && alphaTex.width == src.width && alphaTex.height == src.height);
        OfxIoParamsMetal p{};
        if (!makeOfxIoParams(static_cast<uint32_t>(src.width), static_cast<uint32_t>(src.height),
                             row_stride_bytes, flip_y, transfer_mode, mat3x3, flags, hasAlpha, p)) {
            had_error_ = true;
            return false;
        }
        if (static_cast<uint64_t>(p.row_stride_floats4) * p.height * 16ull > dst.length) {
            had_error_ = true;
            return false;
        }
        id<MTLComputeCommandEncoder> enc = [cmd_ computeCommandEncoder];
        [enc setComputePipelineState:dev_.ofxOutPso()];
        [enc setTexture:src atIndex:0];
        [enc setTexture:(hasAlpha ? alphaTex : src) atIndex:1];
        [enc setBuffer:dst offset:0 atIndex:0];
        [enc setBytes:&p length:sizeof(p) atIndex:1];
        MTLSize tgs = MTLSizeMake((p.width + 15u) / 16u, (p.height + 15u) / 16u, 1u);
        [enc dispatchThreadgroups:tgs threadsPerThreadgroup:MTLSizeMake(16u, 16u, 1u)];
        [enc endEncoding];
        return true;
    }
}

} // namespace

std::unique_ptr<IGpuDevice> createMetalDevice(const std::string& compiled_shader_dir,
                                              void* external_mtl_device,
                                              void* external_mtl_queue) {
    auto dev = std::make_unique<MetalDevice>(compiled_shader_dir, external_mtl_device, external_mtl_queue);
    return dev->valid() ? std::move(dev) : nullptr;
}

} // namespace film::compute
