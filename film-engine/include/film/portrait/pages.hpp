#pragma once
// Vectors the size of a picture, whose memory goes back to the system as they end. The general
// allocator keeps large blocks it was given back, which counts against a phone app's limit.

#include <cstddef>
#include <memory>
#include <new>
#include <vector>

#if defined(__APPLE__)
#include <sys/mman.h>
#endif

namespace film::portrait {

template <typename T> struct Pages {
    using value_type = T;
    Pages() = default;
    template <typename U> Pages(const Pages<U>&) noexcept {}

#if defined(__APPLE__)
    T* allocate(std::size_t n) {
        if (n * sizeof(T) < kLarge) return std::allocator<T>().allocate(n);
        void* p = mmap(nullptr, n * sizeof(T), PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
        if (p == MAP_FAILED) throw std::bad_alloc();
        return static_cast<T*>(p);
    }
    void deallocate(T* p, std::size_t n) noexcept {
        if (n * sizeof(T) < kLarge) std::allocator<T>().deallocate(p, n); else munmap(p, n * sizeof(T));
    }
    static constexpr std::size_t kLarge = 1 << 20;
#else
    T* allocate(std::size_t n) { return std::allocator<T>().allocate(n); }
    void deallocate(T* p, std::size_t n) noexcept { std::allocator<T>().deallocate(p, n); }
#endif
    template <typename U> bool operator==(const Pages<U>&) const noexcept { return true; }
};

template <typename T> using Large = std::vector<T, Pages<T>>;

} // namespace film::portrait
