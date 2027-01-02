#pragma once
// A photograph and its depth as two layers a lens can see around: the picture with soft coverage at
// outlines, and behind it the picture with everything near painted out where a wide opening sees past
// it. The depth map only says roughly where an outline runs. Inside a band around it the closed-form
// matting equations (Levin, Lischinski and Weiss 2008) read how much of each pixel is the near side
// from the photograph itself, and the two sides' colours are separated coarse to fine (after Germer et
// al. 2020).

#include <cstdint>

#include "film/portrait/pages.hpp"

namespace film::portrait {

struct LayerInput {
    const float* rgba = nullptr;           // scene-linear, interleaved, `width` x `height`
    int width = 0, height = 0;
    const float* inverse_depth = nullptr;  // 1/m, `depth_width` x `depth_height`, 0 at infinity
    int depth_width = 0, depth_height = 0;
    const float* matte = nullptr;          // optional 0..1 cutout of the subjects, `width` x `height`
    double focal_pixels = 0;               // the photograph's focal length in its own pixels
    double pupil_radius = 0;               // the widest the lens opens, metres
    /// How far around an outline coverage is worked out from the photograph's colours: -1 cuts along the
    /// depth map, 0 is the usual band, 1 is twice as wide, for looser hair.
    double edge_refinement = 0;
};

struct Layers {
    int width = 0, height = 0;
    Large<float> front;        // RGBA: colour, and how much of the pixel it covers
    Large<float> front_depth;  // 1/m
    Large<float> back;         // RGBA: colour, and how much of it was painted in
    Large<float> back_depth;
    Large<float> depth;        // 1/m before outlines were worked on
    /// Coverage as a local straight line of the colour, `alpha = rgb . xyz + w`, and where the front's
    /// colour is not the photograph's own: what carries the outlines to a larger copy of the picture.
    Large<float> line;         // RGBA
    Large<float> mixed;        // 0..1
    bool outlines = false;
};

Layers buildLayers(const LayerInput& input);

} // namespace film::portrait
