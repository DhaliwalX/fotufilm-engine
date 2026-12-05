// FilmStatsReduceU16.slang — Core-baseline WebGPU/Metal/Vulkan threadgroup-privatized 4x256 density histogram
// over RGBA16Uint DevelopedFilm (4 KB groupshared memory -> 256x less global atomic contention at 4K!).
// Canonical bindings: buffer(0) Uniform, buffer(1) RWStructuredBuffer<Atomic<uint>>, texture(0) DevelopedFilmU16.

#include "common/spectral_math.slang"

struct FilmStatsParams {
    uint  width;
    uint  height;
    uint  valid_x0;
    uint  valid_y0;
    uint  valid_x1;
    uint  valid_y1;
    float bin_min_d;
    float bin_max_d;
};

[[vk::binding(0, 0)]] ConstantBuffer<FilmStatsParams>  gParams;
[[vk::binding(1, 0)]] RWStructuredBuffer<Atomic<uint>> gHistOut; // 4*256 + 1 = 1025 uints
[[vk::binding(2, 0)]] Texture2D<uint4>                 gDevelopedFilm;

groupshared Atomic<uint> sHist[1025];

uint densityToBin(float d)
{
    float t = clamp((d - gParams.bin_min_d) / max(gParams.bin_max_d - gParams.bin_min_d, 1e-4f), 0.0f, 0.99999f);
    return min(uint(t * 256.0f), 255u);
}

[shader("compute")]
[numthreads(16, 16, 1)]
void filmStatsReduceU16(uint3 tid : SV_DispatchThreadID, uint gIdx : SV_GroupIndex)
{
    // Clear threadgroup histogram (256 threads x 4 bins + 1 valid counter)
    sHist[gIdx +   0u].store(0u);
    sHist[gIdx + 256u].store(0u);
    sHist[gIdx + 512u].store(0u);
    sHist[gIdx + 768u].store(0u);
    if (gIdx == 0u) sHist[1024u].store(0u);
    GroupMemoryBarrierWithGroupSync();

    if (tid.x < gParams.width && tid.y < gParams.height &&
        tid.x >= gParams.valid_x0 && tid.x < gParams.valid_x1 &&
        tid.y >= gParams.valid_y0 && tid.y < gParams.valid_y1) {
        float4 d = unpackDensityUint16(gDevelopedFilm.Load(int3(int(tid.x), int(tid.y), 0)));
        sHist[  0u + densityToBin(d.x)].add(1u);
        sHist[256u + densityToBin(d.y)].add(1u);
        sHist[512u + densityToBin(d.z)].add(1u);
        sHist[768u + densityToBin(d.w)].add(1u);
        sHist[1024u].add(1u);
    }
    GroupMemoryBarrierWithGroupSync();

    // Flush non-zero local bins once per 256-pixel threadgroup
    uint c0 = sHist[gIdx +   0u].load(); if (c0 != 0u) gHistOut[gIdx +   0u].add(c0);
    uint c1 = sHist[gIdx + 256u].load(); if (c1 != 0u) gHistOut[gIdx + 256u].add(c1);
    uint c2 = sHist[gIdx + 512u].load(); if (c2 != 0u) gHistOut[gIdx + 512u].add(c2);
    uint c3 = sHist[gIdx + 768u].load(); if (c3 != 0u) gHistOut[gIdx + 768u].add(c3);
    if (gIdx == 0u) {
        uint cv = sHist[1024u].load();
        if (cv != 0u) gHistOut[1024u].add(cv);
    }
}
