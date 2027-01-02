#pragma once
// The two ends of a depth model: the picture it is shown, and the distances it answers, both as the
// portrait renderer and the editor want them. Which model runs in between is the host's business.

#include <vector>

#include "film/portrait/pages.hpp"

namespace film::portrait {

/// The photograph as a depth model is trained to see one: exposed to a middle grey, a soft shoulder, sRGB
/// in 0..1, `3 * width * height` floats plane by plane. `turns` are the quarter turns to
/// the left that stand it upright. `rgba` is scene-linear Rec. 2020. `crop` shows a part of it closer: the
/// upright picture's corners from the top left, row by row, exposed as the whole is; negative is all of it.
std::vector<float> depthInput(const float* rgba, int width, int height, int turns, int out_width, int out_height, int crop = -1);

inline constexpr int kDepthCrops = 4;

/// The model's answers for the whole picture and for its crops, one after another, as one answer of twice
/// the width and height: distances are the whole picture's, outlines the crops'.
Large<float> mergeDepth(const float* whole, const float* crops, int width, int height);

/// A model's distances for a focal length of one picture width, turned back onto the photograph as it is
/// stored, as 1/m. `width` and `height` are the model's picture.
std::vector<float> inverseDepth(const float* canonical, int width, int height, int turns, double focal_over_width);

/// As `ff_depth_colors_t` says.
enum class DepthColors { grey, rainbow, heat, ocean, focus };

/// Distances to look at, with what the lens holds sharp marked. Scene-linear Rec. 2020 RGBA. `pupil` is the
/// opening's diameter in metres.
void depthPicture(const Large<float>& inverse, int width, int height, double focal_over_width,
                  double focus_metres, double pupil, DepthColors colors, float* rgba);

/// Metres to what stands at a unit point, from the distances just around it.
double distanceAt(const Large<float>& inverse, int width, int height, double u, double v);

} // namespace film::portrait
