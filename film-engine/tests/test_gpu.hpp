#pragma once
#include "film/compute/backend.hpp"
#include "test_gpu.h"

#include <memory>
#include <string>

/// Opens the backend `shader_dir` was compiled for; null when this build or machine lacks it.
inline std::unique_ptr<film::compute::IGpuDevice> createTestDevice(const std::string& shader_dir) {
    if (test_gpu_backend(shader_dir.c_str()) == FF_GPU_VULKAN) {
#if defined(FILM_ENABLE_VULKAN)
        return film::compute::createVulkanDevice(shader_dir);
#endif
    } else {
#if defined(__APPLE__)
        return film::compute::createMetalDevice(shader_dir);
#endif
    }
    return nullptr;
}
