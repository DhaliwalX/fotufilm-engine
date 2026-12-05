// SeparableBlur.slang — Energy-conserving per-channel 1D separable Gaussian blur (MTF, Halation, DIR, OutputEffects).
// Precomputes symmetric Gaussian weights once per threadgroup in groupshared memory (eliminates >99% of exp() ALU ops!).
// Canonical bindings: buffer(0) Uniform, texture(0) SrcTex, texture(1) WTexture2D<float4>.

struct BlurParams {
    uint   width;
    uint   height;
    int    dir_x;
    int    dir_y;
    float4 sigma_px; // Per-channel Gaussian sigma in pixels (<= 0.05 -> identity)
    int    radius;   // Half-window taps (clamped <= 64)
    float  pad0;
    float  pad1;
    float  pad2;
};

[[vk::binding(0, 0)]] ConstantBuffer<BlurParams>             gParams;
[[vk::binding(1, 0)]] Texture2D<float4>                      gSrcTex;
[[vk::binding(2, 0)]] [format("rgba32f")] WTexture2D<float4> gDstTex;

groupshared float4 sWeights[65];
groupshared float4 sInvSum;

[shader("compute")]
[numthreads(16, 16, 1)]
void separableBlur(uint3 tid : SV_DispatchThreadID, uint gIdx : SV_GroupIndex)
{
    int rad = clamp(gParams.radius, 0, 64);

    if (rad > 0) {
        if (gIdx <= uint(rad)) {
            float kf = float(gIdx * gIdx);
            float4 w;
            w.x = (gParams.sigma_px.x > 0.05f) ? exp(-kf * (0.5f / (gParams.sigma_px.x * gParams.sigma_px.x))) : ((gIdx == 0u) ? 1.0f : 0.0f);
            w.y = (gParams.sigma_px.y > 0.05f) ? exp(-kf * (0.5f / (gParams.sigma_px.y * gParams.sigma_px.y))) : ((gIdx == 0u) ? 1.0f : 0.0f);
            w.z = (gParams.sigma_px.z > 0.05f) ? exp(-kf * (0.5f / (gParams.sigma_px.z * gParams.sigma_px.z))) : ((gIdx == 0u) ? 1.0f : 0.0f);
            w.w = (gParams.sigma_px.w > 0.05f) ? exp(-kf * (0.5f / (gParams.sigma_px.w * gParams.sigma_px.w))) : ((gIdx == 0u) ? 1.0f : 0.0f);
            sWeights[gIdx] = w;
        }
        GroupMemoryBarrierWithGroupSync();

        if (gIdx == 0u) {
            float4 sum = sWeights[0];
            for (int k = 1; k <= rad; ++k) {
                sum += 2.0f * sWeights[k];
            }
            sInvSum = float4(1.0f) / max(sum, float4(1e-12f));
        }
        GroupMemoryBarrierWithGroupSync();
    }

    if (tid.x >= gParams.width || tid.y >= gParams.height) return;

    if (rad == 0) {
        gDstTex.Store(tid.xy, gSrcTex.Load(int3(int(tid.x), int(tid.y), 0)));
        return;
    }

    int maxX = int(gParams.width) - 1;
    int maxY = int(gParams.height) - 1;
    int cx = int(tid.x);
    int cy = int(tid.y);

    float4 acc = gSrcTex.Load(int3(cx, cy, 0)) * sWeights[0];
    for (int k = 1; k <= rad; ++k) {
        int sxP = clamp(cx + k * gParams.dir_x, 0, maxX);
        int syP = clamp(cy + k * gParams.dir_y, 0, maxY);
        int sxM = clamp(cx - k * gParams.dir_x, 0, maxX);
        int syM = clamp(cy - k * gParams.dir_y, 0, maxY);
        acc += (gSrcTex.Load(int3(sxP, syP, 0)) + gSrcTex.Load(int3(sxM, syM, 0))) * sWeights[k];
    }

    gDstTex.Store(tid.xy, acc * sInvSum);
}
