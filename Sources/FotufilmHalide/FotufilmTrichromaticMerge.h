#ifndef FOTUFILM_TRICHROMATIC_MERGE_H
#define FOTUFILM_TRICHROMATIC_MERGE_H
// A trichromatic scan's layer and merge in plain C++, for a build that links no Halide, such as
// one that develops on Vogel alone. The arithmetic is Pipeline/Trichromatic.h's, step for step and
// without fused multiply-adds, so the merged file is the same. Included once, after
// FotufilmTrichromaticMeasure.h.
#include "FotufilmTrichromaticMeasure.h"

namespace fotufilm::trichromatic {
constexpr int kMergeRowsPerTask = 8;

template<typename Row>
inline void for_rows(int height, const Row &row) {
    parallel_for((height + kMergeRowsPerTask - 1) / kMergeRowsPerTask, [&](int task) {
        const int end = std::min(height, (task + 1) * kMergeRowsPerTask);
        for (int y = task * kMergeRowsPerTask; y < end; ++y) row(y);
    });
}

// Catmull-Rom weights: they pass through the samples, so a lined-up layer keeps its detail.
inline std::array<float, 4> catmull_rom(float t) {
#pragma clang fp contract(off)
    const float t2 = t * t, t3 = t2 * t;
    return {0.5f * (-t + 2.0f * t2 - t3), 0.5f * (2.0f - 5.0f * t2 + 3.0f * t3),
            0.5f * (t + 4.0f * t2 - 3.0f * t3), 0.5f * (t3 - t2)};
}

// `layer` at (px, py), the edges holding their outermost sample.
inline float sample_layer(const float *layer, int width, int height, float px, float py) {
#pragma clang fp contract(off)
    // Kept near the plane before the conversion, which has no answer for a float past an int.
    const float left = std::clamp(std::floor(px), -4.0f, float(width) + 4.0f);
    const float top = std::clamp(std::floor(py), -4.0f, float(height) + 4.0f);
    const int x0 = int(left), y0 = int(top);
    const auto wx = catmull_rom(px - std::floor(px)), wy = catmull_rom(py - std::floor(py));
    float value = 0.0f;
    for (int j = 0; j < 4; ++j) {
        const float *line = layer + int64_t(std::clamp(y0 + j - 1, 0, height - 1)) * width;
        float row = 0.0f;
        for (int i = 0; i < 4; ++i) row += wx[i] * line[std::clamp(x0 + i - 1, 0, width - 1)];
        value += wy[j] * row;
    }
    return value;
}

inline uint16_t sixteen_bits(float value) {
#pragma clang fp contract(off)
    return uint16_t(std::clamp((std::isnan(value) ? 0.0f : value) + 0.5f, 0.0f, 65535.0f));
}
}  // namespace fotufilm::trichromatic

extern "C" int32_t fotufilm_trichromatic_layer(const float *rgba, int32_t w, int32_t h,
                                               const float colour[3], float *layer) {
    float weights[3];
    if (!rgba || !layer || !fotufilm::trichromatic::valid_size(w, h)
        || !fotufilm::trichromatic::layer_weights(colour, weights)) return -1;
    fotufilm::trichromatic::for_rows(h, [&](int y) {
#pragma clang fp contract(off)
        const float *in = rgba + int64_t(y) * w * 4;
        float *out = layer + int64_t(y) * w;
        for (int x = 0; x < w; ++x, in += 4) {
            out[x] = in[0] * weights[0] + in[1] * weights[1] + in[2] * weights[2];
        }
    });
    return 0;
}

extern "C" int32_t fotufilm_trichromatic_merge(const float *red, const float *green,
    const float *blue, int32_t w, int32_t h, const float green_affine[6],
    const float blue_affine[6], uint8_t *file, int64_t size) {
    using namespace fotufilm::trichromatic;
    // green's affine[6], blue's affine[6], scale[3]
    float p[15];
    if (!merge_header(red, green, blue, w, h, green_affine, blue_affine, file, size, p)) return -1;
    uint8_t *pixels = file + pixel_offset(h);
    for_rows(h, [&](int y) {
#pragma clang fp contract(off)
        const auto placed = [&](const float *layer, const float *a, float fx, float fy) {
            return sample_layer(layer, w, h, a[0] * fx + a[1] * fy + a[2], a[3] * fx + a[4] * fy + a[5]);
        };
        const float *r = red + int64_t(y) * w;
        uint8_t *out = pixels + int64_t(y) * w * 6;
        for (int x = 0; x < w; ++x, out += 6) {
            const float fx = float(x), fy = float(y);
            const uint16_t rgb[3] = {sixteen_bits(r[x] * p[12]),
                                     sixteen_bits(placed(green, p, fx, fy) * p[13]),
                                     sixteen_bits(placed(blue, p + 6, fx, fy) * p[14])};
            std::memcpy(out, rgb, sizeof(rgb));
        }
    });
    return 0;
}
#endif
