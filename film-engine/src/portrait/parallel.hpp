#pragma once
// Rows of a picture shared out over the cores.

#include <algorithm>
#include <functional>

#if defined(__APPLE__)
#include <dispatch/dispatch.h>
#else
#include <atomic>
#include <thread>
#include <vector>
#endif

namespace film::portrait {

/// Calls `body(begin, end)` over [0, count) in parts of about `grain`, on every core.
inline void parallelFor(int count, int grain, const std::function<void(int, int)>& body) {
    if (count <= 0) return;
    const int parts = (count + grain - 1) / grain;
    if (parts < 2) return body(0, count);
#if defined(__APPLE__)
    struct Work { const std::function<void(int, int)>& body; int count, grain; } work{body, count, grain};
    dispatch_apply_f(size_t(parts), dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), &work, [](void* p, size_t i) {
        auto& w = *static_cast<Work*>(p);
        w.body(int(i) * w.grain, std::min(w.count, (int(i) + 1) * w.grain));
    });
#else
    std::atomic<int> next{0};
    auto run = [&] { for (int i; (i = next++) < parts;) body(i * grain, std::min(count, (i + 1) * grain)); };
    std::vector<std::thread> threads;
    for (int i = 1, n = std::min<int>(parts, int(std::max(1u, std::thread::hardware_concurrency()))); i < n; ++i) threads.emplace_back(run);
    run();
    for (auto& t : threads) t.join();
#endif
}

} // namespace film::portrait
