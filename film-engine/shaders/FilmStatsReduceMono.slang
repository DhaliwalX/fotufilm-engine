// FilmStatsReduceMono.slang — Core-baseline WebGPU/Metal/Vulkan threadgroup-privatized density histogram
// over MonoSilver R32Float DevelopedFilm (1 KB groupshared memory -> 256x less global atomic contention at 4K!).
// Canonical bindings: buffer(0) Uniform, buffer(1) RWStructuredBuffer<Atomic<uint>>, texture(0) DevelopedMonoR32F.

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
[[vk::binding(2, 0)]] Texture2D<float>                 gDevelopedMono;

groupshared Atomic<uint> sMonoHist[257];

uint densityToBin(float d)
{
    float t = clamp((d - gParams.bin_min_d) / max(gParams.bin_max_d - gParams.bin_min_d, 1e-4f), 0.0f, 0.99999f);
    return min(uint(t * 256.0f), 255u);
}

[shader("compute")]
[numthreads(16, 16, 1)]
void filmStatsReduceMono(uint3 tid : SV_DispatchThreadID, uint gIdx : SV_GroupIndex)
{
    sMonoHist[gIdx].store(0u);
    if (gIdx == 0u) sMonoHist[256u].store(0u);
    GroupMemoryBarrierWithGroupSync();

    if (tid.x < gParams.width && tid.y < gParams.height &&
        tid.x >= gParams.valid_x0 && tid.x < gParams.valid_x1 &&
        tid.y >= gParams.valid_y0 && tid.y < gParams.valid_y1) {
        float d = gDevelopedMono.Load(int3(int(tid.x), int(tid.y), 0));
        sMonoHist[densityToBin(d)].add(1u);
        sMonoHist[256u].add(1u);
    }
    GroupMemoryBarrierWithGroupSync();

    uint c = sMonoHist[gIdx].load();
    if (c != 0u) {
        gHistOut[  0u + gIdx].add(c);
        gHistOut[256u + gIdx].add(c);
        gHistOut[512u + gIdx].add(c);
    }
    if (gIdx == 0u) {
        uint cv = sMonoHist[256u].load();
        if (cv != 0u) gHistOut[1024u].add(cv);
    }
}
