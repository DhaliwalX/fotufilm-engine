// SeparableBlurV16.slang — Groupshared-tiled vertical 1D Gaussian blur writing WebGPU-core RGBA16Float.
// Uses 4x64 threads (256 threads) and ~13.3 KB workgroup storage (<< 16 KB WebGPU core baseline limit)
// covering the FULL rad <= 64 range with zero uncached fallback!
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
groupshared float4 sTile[192 * 4]; // (64 + 2*64) rows x 4 cols = 768 float4 (12 KB)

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
[numthreads(4, 64, 1)]
void separableBlurV16(uint3 tid : SV_DispatchThreadID, uint3 gid : SV_GroupID, uint3 ltid : SV_GroupThreadID, uint gIdx : SV_GroupIndex)
{
    int rad = clamp(gParams.radius, 0, 64);

    if (rad > 0) {
        if (gIdx <= uint(rad)) {
            float4 w;
            w.x = blurTapWeight(gParams.sigma_px.x, gIdx);
            w.y = blurTapWeight(gParams.sigma_px.y, gIdx);
            w.z = blurTapWeight(gParams.sigma_px.z, gIdx);
            w.w = blurTapWeight(gParams.sigma_px.w, gIdx);
            sWeights[gIdx] = w;
        }
        GroupMemoryBarrierWithGroupSync();

        if (gIdx == 0u) {
            float4 sum = sWeights[0];
            for (int k = 1; k <= rad; ++k) sum += 2.0f * sWeights[k];
            sInvSum = float4(1.0f) / max(sum, float4(1e-12f));
        }

        int maxX = int(gParams.width) - 1;
        int maxY = int(gParams.height) - 1;
        int sx = clamp(int(gid.x * 4u + ltid.x), 0, maxX);
        int baseY = int(gid.y * 64u) - rad;
        int totalRows = 64 + 2 * rad;
        for (int r = int(ltid.y); r < totalRows; r += 64) {
            int sy = clamp(baseY + r, 0, maxY);
            sTile[r * 4 + int(ltid.x)] = gSrcTex.Load(int3(sx, sy, 0));
        }
        GroupMemoryBarrierWithGroupSync();
    }

    if (tid.x >= gParams.width || tid.y >= gParams.height) return;

    if (rad == 0) {
        gDstTex.Store(tid.xy, gSrcTex.Load(int3(int(tid.x), int(tid.y), 0)));
        return;
    }

    int cy = int(ltid.y) + rad;
    int lx = int(ltid.x);
    float4 acc = sTile[cy * 4 + lx] * sWeights[0];
    for (int k = 1; k <= rad; ++k) {
        acc += (sTile[(cy + k) * 4 + lx] + sTile[(cy - k) * 4 + lx]) * sWeights[k];
    }
    gDstTex.Store(tid.xy, acc * sInvSum);
}
