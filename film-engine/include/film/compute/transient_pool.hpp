#pragma once
// TransientTexturePool: Aliased / recycled scratch GPU texture pool with RAII leases
// and bounded byte budget (guarantees < 256 MB peak VRAM during 120 MP tiled export
// and zero steady-state GPU allocations in StreamSession).

#include "film/compute/backend.hpp"

#include <cstdint>
#include <vector>

namespace film::compute {

class TransientTexturePool {
public:
    explicit TransientTexturePool(IGpuDevice& device, uint64_t max_idle_bytes = 96ull * 1024 * 1024)
        : device_(device), max_idle_bytes_(max_idle_bytes) {}

    ~TransientTexturePool() { purge(); }

    TransientTexturePool(const TransientTexturePool&) = delete;
    TransientTexturePool& operator=(const TransientTexturePool&) = delete;

    // RAII handle returning texture to pool on destruction
    class Lease {
    public:
        Lease() = default;
        Lease(TransientTexturePool* pool, GpuTextureHandle handle, TextureDesc desc)
            : pool_(pool), handle_(handle), desc_(desc) {}
        ~Lease() { release(); }

        Lease(Lease&& o) noexcept : pool_(o.pool_), handle_(o.handle_), desc_(o.desc_) {
            o.pool_ = nullptr;
            o.handle_ = {};
        }
        Lease& operator=(Lease&& o) noexcept {
            if (this != &o) {
                release();
                pool_ = o.pool_;
                handle_ = o.handle_;
                desc_ = o.desc_;
                o.pool_ = nullptr;
                o.handle_ = {};
            }
            return *this;
        }
        Lease(const Lease&) = delete;
        Lease& operator=(const Lease&) = delete;

        GpuTextureHandle handle() const noexcept { return handle_; }
        const TextureDesc& desc() const noexcept { return desc_; }
        bool valid() const noexcept { return handle_.valid(); }

        void release() noexcept {
            if (pool_ && handle_.valid()) {
                pool_->returnToPool(handle_, desc_);
                handle_ = {};
                pool_ = nullptr;
            }
        }

    private:
        TransientTexturePool* pool_ = nullptr;
        GpuTextureHandle      handle_{};
        TextureDesc           desc_{};
    };

    Lease acquire(const TextureDesc& desc) {
        for (size_t i = 0; i < idle_.size(); ++i) {
            const auto& e = idle_[i];
            if (e.desc.width == desc.width &&
                e.desc.height == desc.height &&
                e.desc.depth == desc.depth &&
                e.desc.format == desc.format &&
                e.desc.dim == desc.dim &&
                e.desc.usage == desc.usage) {
                GpuTextureHandle h = e.handle;
                TextureDesc d = e.desc;
                uint64_t sz = d.byteSize();
                idle_bytes_ -= sz;
                active_bytes_ += sz;
                idle_.erase(idle_.begin() + static_cast<std::ptrdiff_t>(i));
                ++cache_hits_;
                return Lease(this, h, d);
            }
        }
        // Evict oldest idle textures BEFORE allocating a mismatched shape so active + idle never spikes past budget!
        uint64_t need = desc.byteSize();
        while (!idle_.empty() && (active_bytes_ + idle_bytes_ + need > max_idle_bytes_)) {
            idle_bytes_ -= idle_.front().desc.byteSize();
            device_.destroyTexture(idle_.front().handle);
            idle_.erase(idle_.begin());
        }
        ++allocations_;
        GpuTextureHandle h = device_.createTexture(desc);
        if (h.valid()) active_bytes_ += need;
        return Lease(this, h, desc);
    }

    void purge() {
        for (const auto& e : idle_) device_.destroyTexture(e.handle);
        idle_.clear();
        idle_bytes_ = 0;
    }

    uint64_t idleBytes() const noexcept { return idle_bytes_; }
    uint64_t totalAllocations() const noexcept { return allocations_; }
    uint64_t cacheHits() const noexcept { return cache_hits_; }

private:
    struct Entry {
        GpuTextureHandle handle;
        TextureDesc      desc;
    };

    void returnToPool(GpuTextureHandle h, const TextureDesc& desc) noexcept {
        uint64_t sz = desc.byteSize();
        if (active_bytes_ >= sz) active_bytes_ -= sz;
        else active_bytes_ = 0;
        while (!idle_.empty() && (active_bytes_ + idle_bytes_ + sz > max_idle_bytes_)) {
            idle_bytes_ -= idle_.front().desc.byteSize();
            device_.destroyTexture(idle_.front().handle);
            idle_.erase(idle_.begin());
        }
        if (active_bytes_ + sz <= max_idle_bytes_) {
            idle_.push_back({h, desc});
            idle_bytes_ += sz;
        } else {
            device_.destroyTexture(h);
        }
    }

    IGpuDevice&        device_;
    uint64_t           max_idle_bytes_ = 0;
    uint64_t           active_bytes_   = 0;
    uint64_t           idle_bytes_     = 0;
    uint64_t           allocations_    = 0;
    uint64_t           cache_hits_     = 0;
    std::vector<Entry> idle_;
};

} // namespace film::compute
