/* The GPU the suites run on follows from the shader folder they are given: SPIR-V modules mean Vulkan,
 * anything else Metal. One build of a suite can so check both backends. */
#ifndef FILM_TEST_GPU_H
#define FILM_TEST_GPU_H

#include "film/capi/film_capi.h"

#include <stdio.h>

static inline ff_gpu_backend_t test_gpu_backend(const char* shader_dir) {
    char path[4096];
    FILE* module = NULL;
    snprintf(path, sizeof(path), "%s/fullscreen_vs.spv", shader_dir);
    module = fopen(path, "rb");
    if (!module) return FF_GPU_METAL;
    fclose(module);
    return FF_GPU_VULKAN;
}

#endif
