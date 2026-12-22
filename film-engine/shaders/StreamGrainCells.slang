// StreamGrainCells.slang — the random part of the streaming grain, one entry per cell of the Voronoi
// lattice instead of three hashes per pixel. A cell is about 36 pixels across at 4K, so a frame has
// some ten thousand of them; the seed moves every frame, so the table is rebuilt every frame.
//
// Entry: pixel p (x and y swapped if |w| = 2) reads texel xy + p * (z, sign(w)) of slice 0 of the
// packed grain. A cell is small enough that the scale error of whole texels stays below a pixel, and
// the border around each packed tile that it never wraps. Monochrome adds 32768 * bank to x.
// Same draws as emulsionHexVertexUV and sampleEmulsionRecordUnitStream, stream 300.
//
// FILM_GRAIN_AXES: the lattice coordinate of a pixel is one term per column plus one per row, bend
// included. Entry i holds xy = column i's term, less the first cell, and zw = row i's.
// Canonical bindings: buffers 0=Uniform, 1=Out

#include "common/spectral_math.slang"
#include "common/emulsion_grain.slang"

#ifdef FILM_GRAIN_AXES
struct GrainAxesParams {
    uint   count;
    int    origin_x;
    int    origin_y;
    uint   pad0;
    float4 cells_per_px;   // xy
};

[[vk::binding(0, 0)]] ConstantBuffer<GrainAxesParams>   gParams;
[[vk::binding(1, 0)]] RWStructuredBuffer<float4>        gAxes;

float latticeWave(float x)
{
    float t = frac(x) * 2.0f;
    float s = min(t, 2.0f - t);
    return s * s * (3.0f - 2.0f * s) * 2.0f - 1.0f;
}

[shader("compute")]
[numthreads(64, 1, 1)]
void streamGrainAxes(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= gParams.count) return;
    // p + 0.11 (wave(0.31 y), wave(0.29 x + 0.25)), sheared: evalEmulsionVoronoiSimplexStream
    float2 p = (float(tid.x) + 0.5f) * gParams.cells_per_px.xy;
    float bendY = latticeWave(p.x * 0.29f + 0.25f) * 0.11f;
    float bendX = latticeWave(p.y * 0.31f) * 0.11f;
    gAxes[tid.x] = float4(p.x - 0.57735027f * bendY - float(gParams.origin_x), 1.15470054f * bendY - float(gParams.origin_y),
                          bendX - 0.57735027f * p.y, 1.15470054f * p.y);
}
#else
struct GrainCellsParams {
    int  origin_x;
    int  origin_y;
    uint width;
    uint height;
    uint seed;
    uint isotropic;
    uint mono;
    uint phases;
    float2 cell_px;        // cell spacing
    float2 tile;           // packed grain tile, without its border
    float  border;
    float  pad0;
    float  pad1;
    float  pad2;
};

[[vk::binding(0, 0)]] ConstantBuffer<GrainCellsParams>  gParams;
[[vk::binding(1, 0)]] RWStructuredBuffer<float4>        gCells;

[shader("compute")]
[numthreads(8, 8, 1)]
void streamGrainCells(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= gParams.width || tid.y >= gParams.height) return;
    const uint stream = 300u;
    int2 v = int2(int(tid.x) + gParams.origin_x, int(tid.y) + gParams.origin_y);
    uint h0 = emulsionHash2D(v, stream, gParams.seed);
    uint h1 = pcgHash(h0 ^ 0xA24BAED4u);
    bool swapXY = (gParams.isotropic != 0u) && ((h0 & 4u) != 0u);
    float2 s = float2(((h0 & 1u) != 0u) ? -1.0f : 1.0f, ((h0 & 2u) != 0u) ? -1.0f : 1.0f);
    float2 centre = float2(float(v.x) + 0.5f * float(v.y), 0.86602540f * float(v.y)) * gParams.cell_px - float2(0.5f);
    if (swapXY) { s = s.yx; centre = centre.yx; }

    // The draw is where in the tile the cell's centre lands; step back from there to pixel (0, 0).
    float2 at = float2(hashToUnitFloat(h0), hashToUnitFloat(h1)) * gParams.tile - centre * s;
    float2 texel = floor(at);
    float phases = float(gParams.phases);
    float2 phase = min(floor((at - texel) * phases), float2(phases - 1.0f));
    float2 base = texel + float2(gParams.border) + phase * (gParams.tile + 2.0f * gParams.border);
    if (gParams.mono != 0u) base.x += 32768.0f * float((emulsionHash2D(v, stream + 77u, gParams.seed) >> 3u) & 3u);
    gCells[tid.y * gParams.width + tid.x] = float4(base, s.x, swapXY ? 2.0f * s.y : s.y);
}
#endif
