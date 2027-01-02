#pragma once
// Takes a photograph again through another lens: rays through the lens's own glass into the photograph
// and its depth, before any film sees the light.

#include "film/compute/backend.hpp"
#include "film/portrait/depth_layers.hpp"
#include "film/portrait/taking_lens.hpp"

#include <functional>
#include <string>
#include <vector>

namespace film::portrait {

struct PortraitPhoto {
    LayerInput layers;             // the copy outlines are worked out on
    const float* rgba = nullptr;   // the photograph at the size it is kept at, or null for the copy itself
    int width = 0, height = 0;
};

struct PortraitSettings {
    double f_number = 0;       // 0: wide open
    double focus_metres = 1;
    double flare = -1;         // reflectance of one surface; below 0 the lens's own, 0 none
    int    rays = 1040;        // per pixel
    int    width = 0, height = 0;  // the whole picture's size; 0: the photograph's
    int    part_x = 0, part_y = 0, part_width = 0, part_height = 0;  // the part of it delivered; 0 wide: all
};

struct PortraitResult {
    double gap = 0;            // rear glass to sensor, mm
    double coverage = 1;       // the share of the photograph's view the lens covers; below 1 the lens is stretched to it
    double seconds = 0;
    bool   cancelled = false;
};

class PortraitRenderer {
public:
    explicit PortraitRenderer(compute::IGpuDevice& device) : device_(device) {}
    ~PortraitRenderer();
    PortraitRenderer(const PortraitRenderer&) = delete;
    PortraitRenderer& operator=(const PortraitRenderer&) = delete;

    /// Works the photograph into layers and keeps them on the GPU for any number of renders.
    bool setPhoto(const PortraitPhoto& photo, std::string& error);
    bool hasPhoto() const noexcept { return width_ > 0; }

    /// The distances the photograph was set with, drawn to its outlines: 1/m at the outline copy's size.
    const Large<float>& distances() const noexcept { return distances_; }
    int distanceWidth() const noexcept { return scene_width_; }
    int distanceHeight() const noexcept { return scene_height_; }
    double focalOverWidth() const noexcept { return focal_ / scene_width_; }

    /// Renders into `out`, RGBA floats for the part or the whole. A part's pixels are the whole picture's own. `progress` hears 0..1 and answers false to stop.
    bool render(const TakingLens& lens, const PortraitSettings& settings, float* out,
                const std::function<bool(double)>& progress, PortraitResult& result, std::string& error);

private:
    struct Sheet { compute::GpuTextureHandle full, small; };
    struct Level { uint32_t x, y, width, height; };

    bool pipelines(std::string& error);
    void release();
    bool shrink(const Sheet& sheet, std::string& error);

    compute::IGpuDevice& device_;
    compute::GpuComputePipelineHandle rays_{}, survey_{}, flare_{}, compose_{}, halve_{};
    compute::GpuSamplerHandle linear_{};
    Sheet front_{}, back_{};
    compute::GpuTextureHandle depths_{};
    compute::GpuBufferHandle ranges_{};
    Large<float> distances_;
    std::vector<Level> levels_;
    std::vector<std::array<uint32_t, 4>> range_levels_;
    int width_ = 0, height_ = 0, scene_width_ = 0, scene_height_ = 0;
    double focal_ = 0, nearest_ = 1, farthest_ = 0, typical_ = 1;
};

} // namespace film::portrait
