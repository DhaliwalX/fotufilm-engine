// SeparableBlurH16.slang — Groupshared-tiled horizontal 1D Gaussian blur writing WebGPU-core RGBA16Float.
// Uses only ~5.1 KB workgroup storage (<< 16 KB WebGPU core baseline limit) for all rad <= 64.
// Canonical bindings: buffer(0) Uniform, texture(0) SrcTex, texture(1) WTexture2D<float4> (rgba16f).

struct BlurParams {
    uint   width;
    uint   height;
    int    dir_x;
    int    dir_y;
    float4 sigma_px;
    int    radius;
    float  pad0;
    float  pad1;
    float  pad2;
};

[[vk::binding(0, 0)]] ConstantBuffer<BlurParams>             gParams;
[[vk::binding(1, 0)]] Texture2D<float4>                      gSrcTex;
[[vk::binding(2, 0)]] [format("rgba16f")] WTexture2D<float4> gDstTex;

groupshared float4 sWeights[65];
groupshared float4 sInvSum;
groupshared float4 sStrip[256]; // 128 tile pixels + 2 * 64 apron = 256 float4 (4 KB)

// One tap of the normalised 1D kernel for a Gaussian of `sigma` pixels, before normalisation.
// A Gaussian sampled at pixel centres loses its width as sigma falls under a pixel (at 0.3 px its
// variance is a twelfth of the intended one), so below 0.6 px the kernel is the three-tap one whose
// variance is exactly sigma^2: [s2/2, 1 - s2, s2/2]. The two agree where they meet.
float blurTapWeight(float sigma, uint k)
{
    if (sigma <= 0.05f) return (k == 0u) ? 1.0f : 0.0f;
    if (sigma < 0.6f) {
        float s2 = sigma * sigma;
        return (k == 0u) ? (1.0f - s2) : ((k == 1u) ? (0.5f * s2) : 0.0f);
    }
    float kf = float(k * k);
    return exp(-kf * (0.5f / (sigma * sigma)));
}

[shader("compute")]
[numthreads(128, 1, 1)]
void separableBlurH16(uint3 tid : SV_DispatchThreadID, uint3 gid : SV_GroupID, uint3 ltid : SV_GroupThreadID)
{
    int rad = clamp(gParams.radius, 0, 64);
    uint lx = ltid.x;

    if (rad > 0) {
        if (lx <= uint(rad)) {
            float4 w;
            w.x = blurTapWeight(gParams.sigma_px.x, lx);
            w.y = blurTapWeight(gParams.sigma_px.y, lx);
            w.z = blurTapWeight(gParams.sigma_px.z, lx);
            w.w = blurTapWeight(gParams.sigma_px.w, lx);
            sWeights[lx] = w;
        }
        GroupMemoryBarrierWithGroupSync();

        if (lx == 0u) {
            float4 sum = sWeights[0];
            for (int k = 1; k <= rad; ++k) sum += 2.0f * sWeights[k];
            sInvSum = float4(1.0f) / max(sum, float4(1e-12f));
        }

        // Cooperatively load horizontal strip [groupX0 - rad .. groupX0 + 127 + rad] once per group
        int maxX = int(gParams.width) - 1;
        int cy = min(int(gid.y), int(gParams.height) - 1);
        int baseX = int(gid.x * 128u) - rad;
        int totalLoad = 128 + 2 * rad;
        for (int idx = int(lx); idx < totalLoad; idx += 128) {
            int sx = clamp(baseX + idx, 0, maxX);
            sStrip[idx] = gSrcTex.Load(int3(sx, cy, 0));
        }
        GroupMemoryBarrierWithGroupSync();
    }

    if (tid.x >= gParams.width || tid.y >= gParams.height) return;

    if (rad == 0) {
        gDstTex.Store(tid.xy, gSrcTex.Load(int3(int(tid.x), int(tid.y), 0)));
        return;
    }

    int center = int(lx) + rad;
    float4 acc = sStrip[center] * sWeights[0];
    for (int k = 1; k <= rad; ++k) {
        acc += (sStrip[center + k] + sStrip[center - k]) * sWeights[k];
    }
    gDstTex.Store(tid.xy, acc * sInvSum);
}
