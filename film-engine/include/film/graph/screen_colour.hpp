// Screen (Digital Reference) red correction for simulated colour negatives.
//
// The receiver's three film records are shown as Display P3. Simulated negatives separate reds further than
// that needs, while blues and greens come out about right, so reds of every strength print too
// strong. This acts only where the red record is lighter than both others, by how far it clears the nearer
// one. Most of the excess is taken off red itself and a little returned to green and blue, in the balance
// that keeps a red's lightness: green and blue alone would brighten it. Neutrals have no such excess and
// stay exactly where they were, as do blues, greens and cyans.
#pragma once

#include <algorithm>
#include <array>

namespace film::graph {

struct ScreenRedHold {
    float green = 0.0f; // Share of red's excess added to the green record
    float blue  = 0.0f; // Share added to the blue record
    float red   = 0.0f; // Share taken off the red record
    float knee  = 0.03f; // Excess (log10) below which the correction fades in, so near-neutrals keep still

    constexpr bool active() const noexcept { return green != 0.0f || blue != 0.0f || red != 0.0f; }
};

inline constexpr ScreenRedHold kScreenRedHoldOff{};
inline constexpr ScreenRedHold kScreenRedHoldNegative{0.08f, 0.09f, 0.20f, 0.03f};

// `read` holds the unmixed records in log10 about mid-grey; lower is lighter. BuildDigitalReferenceLUT.slang
// does the same on the GPU.
inline std::array<float, 3> holdScreenReds(std::array<float, 3> read, const ScreenRedHold& hold) noexcept {
    const float clear = std::max(std::min(read[1], read[2]) - read[0], 0.0f);
    const float e     = clear * clear / (clear + std::max(hold.knee, 1e-6f));
    return {read[0] + hold.red * e, read[1] - hold.green * e, read[2] - hold.blue * e};
}

} // namespace film::graph
