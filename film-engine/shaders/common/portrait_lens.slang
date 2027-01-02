// What the portrait shaders share: the lens as its surfaces, and random numbers.
// Lengths in millimetres. The prescription is stored sensor first, so a ray runs from the sensor to the scene.

static const uint kWavelengths = 13u;

struct PortraitParams {
    uint4  size;        // output width, height, first row of this pass, rays per pixel in all
    uint4  rays;        // rays this pass, rays before it, lens surfaces, 1: a white scene
    float4 place;       // the scene's centre and the photograph's focal length, and an output pixel, all in the scene's pixels
    float4 lens;        // rear glass to sensor, entrance pupil behind the front glass, tangent scale, largest tangent of the table
    float4 opening;     // stop radius, blades (0: a circle), rotation, saw
    float4 depth;       // nearest and farthest 1/m, the 1/m in focus, sample spacing per 1/m in the picture's own pixels
    float4 scene;       // the scene's width and height (the grid of its depths), rounding of the blades, reach of the image heights
    uint4  tables;      // levels of smaller pictures, levels of depth ranges, image heights in the tangent table, flare pairs
    float4 flare;       // rear glass radius, reflectance squared, largest tangent of the photograph, first column of this pass
    float4 noise;       // a pixel's noise that will do, as a share of its light; light too dark to matter; rays before that is asked
    float4 levels[12];  // smaller pictures in their sheet: x, y, width, height
    uint4  ranges[14];  // depth ranges: first entry, width, height
};

uint pcg(uint v) { uint s = v * 747796405u + 2891336453u; uint w = ((s >> ((s >> 28u) + 4u)) ^ s) * 277803737u; return (w >> 22u) ^ w; }
float rnd(inout uint s) { s = pcg(s); return float(s >> 8u) * 5.9604644775390625e-8f; }

bool stopOpen(float2 p, float4 opening, float rounding)
{
    float r2 = dot(p, p);
    if (r2 > opening.x * opening.x) return false;
    if (opening.y < 1.0f) return true;
    float sector = 6.283185307f / opening.y, inner = opening.x * cos(sector * 0.5f) * (1.0f - opening.w);
    if (r2 <= inner * inner) return true;
    float k = (atan2(p.y, p.x) + opening.z) / sector, f = k - floor(k);
    // An equal-area polygon mixed with the circle; the saw cuts the notch some early diaphragms leave.
    float polygon = cos(sector * 0.5f) / cos((f - 0.5f) * sector);
    return sqrt(r2) <= opening.x * lerp(polygon, 1.0f, rounding) * (1.0f - opening.w * f);
}
