#pragma once
// A photographic lens as its glass: spherical surfaces read from a JSON prescription, traced with exact
// refraction. Everything the portrait renderer needs to know of a lens is worked out here, once per
// lens, focus and aperture. No particular lens lives in code: each is one file in film-engine/lenses.
//
// The file, in millimetres, surfaces from the scene to the sensor:
//   name, source, scale (multiplies every length), max_aperture, frame [w, h], surface_reflectance,
//   surfaces [{r, t, glass, clear}]: t and glass describe what follows the surface; glass is null for
//     air, {nd, vd} or {n: [[um, index] x3]}; clear is the semi-diameter (left out: the axial cone + 4%)
//   stop {after: 1-based surface, at: distance or fraction: 0..1}
//   diaphragm {default, versions {name: {blades, rounding, saw [[f-number, depth]...]}}}

#include <array>
#include <cstdint>
#include <string>
#include <string_view>
#include <vector>

namespace film::portrait {

inline constexpr int kWavelengths = 13;
inline constexpr int kHeights     = 33;  // image heights, centre to just past the corner
inline constexpr int kMaxSurfaces = 32;

struct Ray {
    double x = 0, y = 0, z = 0;
    double u = 0, v = 0, w = 1;
};

/// The opening at one f-number.
struct Opening {
    double radius   = 0;  // at the stop, mm
    int    blades   = 0;  // 0: a plain circle
    double rounding = 0;
    double saw      = 0;  // depth of the notch each blade leaves
};

/// Where the open part of the rear glass lies for one image height, on the rear vertex plane.
struct PupilBox { float x0, x1, y1, unused; };

class TakingLens {
public:
    /// Reads and checks a prescription; false with a reason for one that cannot be traced.
    static bool parse(std::string_view json, TakingLens& out, std::string& error);

    const std::string& name() const noexcept { return name_; }
    double focalLength() const noexcept { return focal_; }
    double backFocus() const noexcept { return back_focus_; }
    double frontFocus() const noexcept { return front_focus_; }
    double maxAperture() const noexcept { return fno_; }
    double halfDiagonal() const noexcept { return half_diagonal_; }
    double frameWidth() const noexcept { return frame_[0]; }
    double frameHeight() const noexcept { return frame_[1]; }
    double reflectance() const noexcept { return reflectance_; }
    /// The entrance pupil behind the front vertex: where scene distance is measured from.
    double entrancePupil() const noexcept { return entrance_pupil_; }
    double rearClear() const noexcept { return surfaces_.back().clear; }
    size_t surfaceCount() const noexcept { return surfaces_.size(); }

    Opening opening(double f_number) const;

    /// Rear vertex to sensor for a subject `metres` from the entrance pupil, set where axial contrast
    /// at 20 lp/mm is best, as a photographer focuses.
    double focus(double metres, double f_number) const;

    std::array<PupilBox, kHeights> pupilBoxes(double gap, double stop_radius) const;

    /// The chief ray's tangent in the scene for image heights evenly spaced from 0 to `reach()`.
    std::vector<double> chiefTangents(double gap, int count) const;
    double reach() const noexcept { return half_diagonal_ * 1.11; }

    /// The prescription as the GPU reads it, sensor first: curvature, gap to the next surface, clear
    /// radius squared, distance to the stop in this gap or -1.
    std::vector<std::array<float, 4>> gpuSurfaces() const;
    /// Refractive indices sensor first, `surfaceCount() + 1` for each wavelength, ending in air.
    std::vector<float> gpuIndices() const;
    /// The reflecting surfaces, sensor first, as every pair (later, earlier) light can bounce between.
    std::vector<std::array<uint32_t, 2>> ghostPairs() const;

    static double wavelength(int i) noexcept { return .43 + .02 * i; }  // um
    /// How much of each wavelength the red, green and blue records take; each column sums to 1.
    static const std::array<std::array<double, 3>, kWavelengths>& response() noexcept;

private:
    struct Surface {
        double r = 0, t = 0, clear = 0, z = 0;
        std::array<double, 3> cauchy{1, 0, 0};
        bool air = true;  // what follows it
    };
    struct Version { std::string name; double blades = 0, rounding = 0; std::vector<std::array<double, 2>> saw; };

    double index(size_t surface, double lam) const noexcept;
    bool   paraxial(bool reversed, double& focal, double& back) const;
    /// Traces through every surface. `reverse`: sensor to scene. `stop_radius` < 0 leaves the stop open.
    bool   trace(Ray& ray, double lam, bool reverse, double stop_radius, double* stop_x, double* stop_y,
                 double* heights = nullptr, bool clip = true) const;
    double contrast(double gap, double distance, double f_number) const;

    std::string          name_;
    std::vector<Surface> surfaces_;
    std::vector<Version> versions_;
    size_t version_ = 0, stop_after_ = 0;
    double stop_z_ = 0, fno_ = 0, focal_ = 0, back_focus_ = 0, front_focus_ = 0, half_diagonal_ = 0;
    double reflectance_ = .015, entrance_pupil_ = 0, stop_full_ = 0, rear_ = 0;
    std::array<double, 2> frame_{36, 24};
};

} // namespace film::portrait
